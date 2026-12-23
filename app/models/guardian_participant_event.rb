class GuardianParticipantEvent < ApplicationRecord
  self.implicit_order_column = "created_at"

  has_paper_trail

  belongs_to :guardian
  belongs_to :participant_event

  include SyncsRegistration
  include ThrottledStamp
  syncs_registration cause: :guardian_changed

  # A guardian finishing the portal can be the last thing a registration was
  # waiting for. The sync looks the registration up fresh, so it sees this
  # row's committed status whatever the caller had loaded.
  def registration_sync_cause
    saved_change_to_status? && completed? ? :guardian_completed : super
  end
  has_one :participant, through: :participant_event
  has_one :event, through: :participant_event
  has_many :emergency_contacts, dependent: :destroy
  accepts_nested_attributes_for :emergency_contacts, allow_destroy: true, reject_if: :all_blank

  has_many :consents, dependent: :nullify

  encrypts :invite_token_ciphertext

  enum :status, { pending: "pending", in_progress: "in_progress", completed: "completed" }

  validates :guardian_id, presence: true
  validates :participant_event_id, presence: true, uniqueness: { scope: :guardian_id }
  # Guardian#email_differs_from_participants can't see this pairing until the
  # link exists, so a freshly created guardian is checked here instead. Create
  # only: existing links are updated constantly (invite tokens, status) and
  # must not be held hostage by historical data.
  validate :guardian_email_differs_from_participant, on: :create

  before_create :set_invited_via_email

  def invite_token
    invite_token_ciphertext
  end

  def generate_invite_token!
    return invite_token if invite_token_ciphertext.present?

    # The invitation mailer and SMS job both call this concurrently on a fresh
    # record. with_lock reloads under a row lock, so the re-check sees a token
    # the other job just committed instead of overwriting it — an overwritten
    # token means the already-delivered link 404s forever.
    with_lock do
      next invite_token if invite_token_ciphertext.present?

      token = SecureRandom.urlsafe_base64(32)
      update!(
        invite_token_ciphertext: token,
        invite_token_digest: Digest::SHA256.hexdigest(token),
        invite_token_issued_at: Time.current
      )
      token
    end
  end

  # The token for a link that is going out now. Every send carries a new one and
  # the link before it stops working, so an old copy never comes back to life.
  # The exception is a link minted or used in the last hour: emails that go out
  # together share it, and a guardian isn't cut off half way through a form.
  def renew_invite_token!
    with_lock do
      in_use = invite_token.present? && !invite_expired? &&
        [ invite_token_issued_at, invite_last_used_at ].compact.any? { |time| time > INVITE_RENEWAL_GRACE.ago }
      unless in_use
        revoke_invite_token! if invite_token.present?
        generate_invite_token!
      end
      update!(invite_token_sent_at: Time.current)
      invite_token
    end
  end

  # The token of a link that works right now, minting one only when there is none.
  def live_invite_token!
    invite_token.present? && !invite_expired? ? invite_token : renew_invite_token!
  end

  # Kills the current portal link outright: the digest is what
  # find_by_invite_token! looks up, so clearing it makes the old URL 404 on the
  # next request. The next generate_invite_token! (the mailer) mints a new one.
  def revoke_invite_token!
    update!(
      invite_token_ciphertext: nil,
      invite_token_digest: nil,
      invite_token_issued_at: nil,
      invite_token_sent_at: nil,
      invite_last_used_at: nil
    )
  end

  # Handing this link to someone counts as sending it: an unstamped invite is
  # treated as dead by #invite_expired?, so an admin copying a link out of the
  # participant page would otherwise paste a URL that 404s on arrival. Only
  # a link that is actually dead is replaced: refreshing a live invite every
  # time would write (and record a PaperTrail version) for nothing.
  #
  # This mints and stamps, so it is for POSTs and jobs. Pages render
  # #portal_url, which never writes, and send staff here (through
  # Admin::ParticipantsController#guardian_portal_link) when it has nothing
  # live to show.
  def invite_url
    portal_url_for(live_invite_token!)
  end

  # The portal link, when there is one that works right now. nil when no token
  # has been minted yet or its window has lapsed: a link that would 404 on
  # arrival is never handed out. Read-only, so safe to call from a view.
  def portal_url
    return if invite_expired?

    token = invite_token
    portal_url_for(token) if token.present?
  end

  INVITE_VALIDITY = 7.days

  # However steadily it is used, a link stops working this long after it was
  # minted. A guardian who is still going gets a new one from the expired page.
  INVITE_MAX_LIFETIME = 30.days

  # See #renew_invite_token!.
  INVITE_RENEWAL_GRACE = 1.hour

  # Bump at most hourly. The window is measured in days, so stamping every
  # request would buy no useful precision and add a write to each page load.
  INVITE_USE_TOUCH_INTERVAL = 1.hour

  # The window slides off whichever happened last: the invite being sent, or the
  # guardian actually using it. Measuring from the send alone would cut off
  # anyone still working through the portal seven days after the first email.
  # A record with neither timestamp has had its invite revoked (an admin changed
  # the guardian's email) or never had one delivered, so its token is dead
  # rather than eternal -- that unstamped-means-forever gap was the original bug.
  def invite_expired?
    last_active_at = [ invite_token_sent_at, invite_last_used_at ].compact.max
    return true if last_active_at.nil?

    issued_at = invite_token_issued_at || invite_token_sent_at
    return true if issued_at && issued_at < INVITE_MAX_LIFETIME.ago

    last_active_at < INVITE_VALIDITY.ago
  end

  # Called on every authenticated portal request. Callers reach this only after
  # find_by_invite_token! has already rejected expired tokens, so this extends a
  # live window and can never resurrect a dead one.
  def touch_invite_use!
    stamp_at_most_every(INVITE_USE_TOUCH_INTERVAL, :invite_last_used_at)
  end

  def mark_accepted!
    update!(accepted_at: Time.current, status: :in_progress)
  end

  def completed?
    status == "completed"
  end

  # The registrations whose portals a verified phone number opens. Participants
  # and staff type a guardian's number in, so having it on file proves nothing:
  # it counts for a registration once the guardian has saved it through that
  # registration's own link, and never when it's the participant's number too.
  scope :opened_by_phone, ->(phone) {
    joins(:guardian, participant_event: :participant)
      .where.not(phone_confirmed_at: nil)
      .merge(Guardian.where(phone: phone))
      .merge(Participant.where.not(phone: phone).or(Participant.where(phone: nil)))
  }

  # Whether other registrations (siblings, other events) use the same guardian row.
  def guardian_shared?
    self.class.where(guardian_id: guardian_id).where.not(id: id).exists?
  end

  def self.find_by_invite_token!(token)
    digest = Digest::SHA256.hexdigest(token)
    # The guardian portal reads guardian, participant_event, participant, and
    # event on every request. eager_load fetches the whole chain in a single
    # joined query instead of five sequential lookups; every association is
    # singular, so the LIMIT 1 stays on the one joined query.
    record = eager_load(:guardian, participant_event: [ :participant, :event ])
      .find_by!(invite_token_digest: digest)
    raise ActiveRecord::RecordNotFound, "Invite has expired" if record.invite_expired?
    record
  end

  # The registration an expired link was for. It opens nothing; it's only good
  # for asking for a fresh link (GuardianFreshLinksController). nil for a link
  # that still works, and for one that was replaced or revoked.
  def self.find_by_expired_token(token)
    record = find_by(invite_token_digest: Digest::SHA256.hexdigest(token.to_s))
    record if record&.invite_expired? && (record.invite_token_sent_at || record.invite_last_used_at)
  end

  private

  def portal_url_for(token)
    host = ENV.fetch("APP_HOST") { Rails.application.config.action_mailer.default_url_options[:host] || "localhost:3000" }

    Rails.application.routes.url_helpers.guardian_portal_url(token: token, host: host)
  end

  def guardian_email_differs_from_participant
    guardian_email = guardian&.email.to_s.strip.downcase
    participant_email = participant_event&.participant&.email.to_s.strip.downcase
    return if guardian_email.blank? || guardian_email != participant_email

    errors.add(:base, "Guardian email cannot be the same as the participant's email address")
  end

  def set_invited_via_email
    self.invited_via_email = guardian.email
  end
end
