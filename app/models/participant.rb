class Participant < ApplicationRecord
  include WalletPassUpdatable
  include DecodableImageAttachment
  include TravelCalendarCacheInvalidatable
  include EmailDeliverability
  include NormalizesPhoneNumbers
  include TrigramSearchable

  # Backed by index_participants_on_search_document; see TrigramSearchable.
  trigram_searchable :legal_first_name, :legal_last_name, :preferred_name, :email

  has_paper_trail

  self.implicit_order_column = "created_at"

  # `phone` is encrypted deterministically because it is queried by exact value
  # (e.g. Ticket lookup, inbound Twilio/Signal message routing).
  # `date_of_birth` is NOT encrypted here because admin filters use SQL range
  # comparisons against it (BETWEEN, <, >), which Rails encryption breaks.
  # Tracked separately — see CodeQL alerts referenced in the PR.
  encrypts :phone, deterministic: true

  belongs_to :user, optional: true
  belongs_to :person, optional: true
  has_many :participant_events, dependent: :destroy
  has_many :events, through: :participant_events
  has_many :guardian_participant_events, through: :participant_events
  has_many :guardians, through: :guardian_participant_events
  has_many :sibling_memberships, dependent: :destroy
  has_many :connected_accounts, dependent: :destroy
  has_many :sibling_groups, through: :sibling_memberships

  has_one_attached :headshot, dependent: :purge_later
  # Deliberately separate from `headshot`, which is the official photo used for
  # event operations (badges, rosters) — changing the public photo must never
  # touch it.
  has_one_attached :public_profile_photo, dependent: :purge_later

  enum :engagement_preference, {
    very_social: "very_social",
    social_with_downtime: "social_with_downtime",
    balanced: "balanced",
    mostly_focused: "mostly_focused",
    very_focused: "very_focused"
  }

  # Public profiles are strictly opt-in. Slugs live under the fixed /p/ prefix,
  # so they can't collide with app routes.
  PUBLIC_PROFILE_SLUG_FORMAT = /\A[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\z/

  validates :legal_first_name, presence: true
  validates :legal_last_name, presence: true
  validates :email, presence: true, format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :date_of_birth, presence: true, on: :onboarding
  validates :headshot, presence: true, on: :onboarding
  validates :phone, e164_phone: true, allow_blank: true
  validate :headshot_content_type
  # The mirror of Guardian#email_differs_from_participants: the guardian portal
  # and the admin edit form can both rewrite a participant's email, and landing
  # it on their own guardian's address collapses the two people into one inbox.
  validate :email_differs_from_guardians, if: :will_save_change_to_email?
  validate :phone_differs_from_guardians, if: :will_save_change_to_phone?
  validates :public_profile_slug, presence: true, if: :public_profile_enabled?
  validates :public_profile_slug,
    uniqueness: true,
    length: { in: 3..40 },
    format: { with: PUBLIC_PROFILE_SLUG_FORMAT, message: "can only contain lowercase letters, numbers, and hyphens" },
    allow_blank: true
  validates :public_profile_name, length: { maximum: 100 }
  # Checked when the profile is turned on or renamed, so a profile from before
  # there was a name to choose can still be edited (and shows a neutral one).
  validate :public_profile_name_is_chosen,
    if: -> { public_profile_enabled? && (public_profile_enabled_changed? || public_profile_name_changed?) }
  validates :public_profile_bio, length: { maximum: 500 }
  validates :public_profile_location, length: { maximum: 100 }
  validates :public_profile_website,
    format: { with: %r{\Ahttps?://[^\s]+\z}, message: "must start with http:// or https://" },
    allow_blank: true
  validates :public_profile_mastodon,
    format: { with: %r{\Ahttps://[^\s]+\z}, message: "must be a Mastodon profile URL or @user@instance handle" },
    allow_blank: true
  validate :public_profile_photo_content_type

  normalizes :public_profile_name, with: ->(value) { value.squish.presence }
  # Accept pasted profile URLs and strip them down to bare handles.
  normalizes :public_profile_github, with: ->(value) {
    value.strip.sub(%r{\Ahttps?://(www\.)?github\.com/}i, "").delete_prefix("@").delete_suffix("/").presence
  }
  normalizes :public_profile_twitter, with: ->(value) {
    value.strip.sub(%r{\Ahttps?://(www\.)?(twitter|x)\.com/}i, "").delete_prefix("@").delete_suffix("/").presence
  }
  normalizes :public_profile_linkedin, with: ->(value) {
    value.strip.sub(%r{\Ahttps?://(www\.)?linkedin\.com/in/}i, "").delete_prefix("@").delete_suffix("/").presence
  }
  normalizes :public_profile_bluesky, with: ->(value) {
    value.strip.sub(%r{\Ahttps?://(www\.)?bsky\.app/profile/}i, "").delete_prefix("@").delete_suffix("/").presence
  }
  # Store Mastodon as a full profile URL: accept `@user@instance.tld` or a URL.
  # The https:// format validation above rejects anything else (e.g. javascript:).
  normalizes :public_profile_mastodon, with: ->(value) {
    value = value.strip
    if (match = value.match(/\A@?([^@\s\/]+)@([^@\s\/]+)\z/))
      "https://#{match[2]}/@#{match[1]}"
    else
      value.presence
    end
  }
  # Bare domains get https://; anything already carrying a scheme (including
  # javascript:) is left alone so the https?:// format validation can reject it.
  normalizes :public_profile_website, with: ->(value) {
    value = value.strip
    value = "https://#{value}" if value.present? && !value.match?(/\A[a-z][a-z0-9+.-]*:/i)
    value.presence
  }

  # Stored stripped and downcased, and `normalizes` rewrites query values the
  # same way, so `where(email:)` matches whatever case was typed.
  # NormalizeStoredEmails brought rows written before this in line.
  normalizes :email, with: EmailAddress::NORMALIZER

  normalizes_phone_number :phone
  before_validation :normalize_public_profile_slug
  before_validation :generate_public_profile_slug, if: -> { public_profile_enabled? && public_profile_slug.blank? }
  after_update_commit :touch_participant_events
  # The profile requirement reads the legal name and date of birth, and the
  # date of birth decides whether a guardian is needed at all.
  after_update_commit :sync_registration_statuses,
    if: -> { saved_change_to_legal_first_name? || saved_change_to_legal_last_name? || saved_change_to_date_of_birth? }
  after_update :clear_adult_freedoms, if: :saved_change_to_date_of_birth?
  # Runs on the HCA sign-in sync too: that saves with validate: false, which
  # still fires commit callbacks. See Invitation.follow_email_change!.
  after_update_commit :move_invitations_to_new_email, if: :saved_change_to_email?
  # Sign-in sync from Hack Club Auth, Slack OAuth and CSV import all land here.
  after_update_commit :invite_to_slack_channels, if: -> { saved_change_to_slack_user_id? && slack_user_id.present? }

  # Onboarding writes this into the required name fields when OIDC claims
  # arrive without a name, so a row can carry it until the person registers.
  NAME_PLACEHOLDER = "Unknown"
  PENDING_NAME_LABEL = "Not registered yet"

  def self.name_placeholder?(value)
    value.blank? || value == NAME_PLACEHOLDER
  end

  # The record an account signing in with `email` may take as its own (one a
  # CSV import made, say). Only ever an unowned one: the email on a record can
  # be edited by people other than its owner, so matching it proves nothing
  # about who the record belongs to.
  #
  # One holding only registrations nobody has opened belongs to the events that
  # made it, and claiming it would show those events everything typed for
  # another. So: a record with a registration the person did open, then the one
  # +event+ alone made, then one nothing is registered on, the oldest each time.
  def self.unclaimed_with_email(email, event:)
    records = where(user_id: nil).where("LOWER(email) = ?", email.to_s.downcase)
      .includes(participant_events: :event).order(:created_at).to_a

    records.find { |record| record.participant_events.any?(&:opened_by_participant?) } ||
      records.find do |record|
        registration = record.participant_events.first
        record.participant_events.one? && registration.event_id == event&.id && !registration.inactive? && !registration.onboarding_held?
      end ||
      records.find { |record| record.participant_events.none? }
  end

  # Makes this unclaimed record +account+'s own. Registrations at other events
  # that it holds and nobody has opened go onto records of their own first.
  # False when another account got there before.
  def claim!(account)
    with_lock do
      return false if user_id.present?

      opened, unopened = participant_events.to_a.partition(&:opened_by_participant?)
      unopened.each(&:move_to_own_participant!) if opened.any?

      # Imported rows can hold data the model would now reject (a phone with no
      # country code), and that shouldn't stop them signing in: the profile step
      # asks them to fix it when they save.
      update_attribute(:user, account)
    end
  end

  # Whether any of this person's registrations, whatever its status, is at an
  # event outside +events+ (a relation, e.g. User#event_admin_events). The
  # record is one row for all their events, so a caller who runs only some of
  # them shouldn't decide things for the rest.
  def registered_outside?(events)
    participant_events.where.not(event_id: events.select(:id)).exists?
  end

  # Whether the record holds anything a PII-restricted role or an API key can't
  # read: birthday, contact details, or what comes with a registration.
  def details_on_file?
    SensitiveFields.restricted_names(self.class).any? { |name| public_send("#{name}_in_database").present? } ||
      headshot.attached? ||
      REGISTRATION_DETAILS.any? { |association| participant_events.where.associated(association).exists? }
  end

  REGISTRATION_DETAILS = %i[
    medical dietary accessibility safeguarding_info accommodation
    emergency_contacts guardian_participant_events travels
  ].freeze

  # One postal address split across columns. Country isn't part of it:
  # country_of_residence stands on its own (age rules).
  ADDRESS_FIELDS = %i[address_line_1 address_line_2 city state postal_code].freeze

  # The subset of +attributes+ this participant has no real value for yet:
  # blank fields, and legal names still on the placeholder. Backfills use it
  # so they never overwrite something the person entered themselves.
  #
  # The address is all or nothing: with any part of one on file, every
  # address field is left alone. A backfilled postcode on someone's own
  # street makes a wrong address, not a fuller one.
  def blank_attributes_only(attributes)
    address_on_file = ADDRESS_FIELDS.any? { |field| public_send(field).present? }

    attributes.select do |field, _value|
      field = field.to_sym
      current = public_send(field)
      if field.in?(ADDRESS_FIELDS)
        !address_on_file
      elsif field.in?(%i[legal_first_name legal_last_name])
        self.class.name_placeholder?(current)
      else
        current.blank?
      end
    end
  end

  # What an event's invitation or import can hold about someone. Not their
  # Slack ID, which only counts when it comes from Slack or Hack Club Auth.
  INVITED_DETAILS = (ParticipantMergeService::PROFILE_FIELDS - %i[slack_user_id]).freeze

  # Moves a registration an event made by inviting or importing this person's
  # address onto their own record. The event starts it on a participant of its
  # own, so it sees and edits only what it supplied, until the person opens
  # onboarding. Callers must have proof the address is theirs: the email Hack
  # Club Auth confirmed for the signed-in account, never one from a form or
  # this record.
  #
  # What the event supplied fills in blanks here and overwrites nothing. Returns
  # the registration, or nil if it turned out to have an owner by now.
  def take_over_registration!(registration)
    registration.with_lock do
      invited = registration.participant
      next if invited == self
      return if invited.user_id.present?

      registration.update!(participant: self)
      invited.carry_sibling_groups_to(self, registration.event)
      fill_in_from(invited)
      headshot.attach(invited.headshot.blob) if invited.headshot.attached? && !headshot.attached?
      invited.discard_after_takeover_by(self) if invited.participant_events.reload.none? && invited.connected_accounts.none?
    end

    registration
  end

  IDENTITY_FIELDS = %i[legal_first_name legal_last_name date_of_birth].freeze

  # The identity fields this participant has a real value for. Once a
  # registration rests on them they only change through staff; one still
  # missing can always be filled in.
  def identity_fields_on_file
    IDENTITY_FIELDS.reject do |field|
      value = public_send(:"#{field}_in_database")
      field == :date_of_birth ? value.nil? : self.class.name_placeholder?(value)
    end
  end

  # Whether a registration other than +participant_event+ was submitted, or
  # signed for, with the name and birthday on file. Events that are over don't
  # count: nothing there still turns on either.
  def identity_relied_on_outside?(participant_event)
    others = participant_events.where.not(id: participant_event.id)
      .where(event_id: Event.where(ends_at: nil).or(Event.where(ends_at: Time.current..)).select(:id))
    return true if others.where.not(code_of_conduct_accepted_at: nil).exists?

    Consent.where(participant_event_id: others.select(:id))
      .where("signed_at IS NOT NULL OR participant_signed_at IS NOT NULL OR guardian_signed_at IS NOT NULL")
      .exists?
  end

  # True until the participant has given us any real legal name.
  def name_pending?
    known_legal_names.empty?
  end

  # Drops the placeholder so pending rows don't read "Unknown Unknown". The
  # fallback is a neutral label rather than the email, since names end up in
  # exports, badges and other places an address shouldn't.
  def full_name
    name_pending? ? PENDING_NAME_LABEL : known_legal_names.join(" ")
  end

  def display_name
    preferred_name.presence || full_name
  end

  # nil when we don't know what to call them, so mailers can fall back to
  # "Hi there".
  def greeting_name
    preferred_name.presence || (legal_first_name unless self.class.name_placeholder?(legal_first_name))
  end

  # "?" for a pending participant, for avatar placeholders.
  def initials
    return "?" if name_pending?

    known_legal_names.map { |name| name[0] }.join.upcase
  end

  def age_on(date)
    return nil unless date_of_birth

    age = date.year - date_of_birth.year
    age -= 1 if date < date_of_birth + age.years
    age
  end

  def minor_on?(date)
    age = age_on(date)
    return false if age.nil?

    age < 18
  end

  def siblings
    Participant
      .joins(:sibling_memberships)
      .where(sibling_memberships: { sibling_group_id: sibling_group_ids })
      .where.not(id: id)
      .distinct
  end

  def sibling_of?(other_participant)
    return false if sibling_group_ids.empty?

    (sibling_group_ids & other_participant.sibling_group_ids).any?
  end

  # Invitations this participant can act on. Held ones are left out: the
  # participant hasn't been told about the event yet, and the dashboard must
  # not be the way they find out.
  #
  # Matched on the account's email, as onboarding does: that one is confirmed by
  # Hack Club Auth, while the one on this record may have been typed in.
  def pending_invitations
    address = user&.email || email

    Invitation.pending.sent.for_email(address).where.not(event_id: event_ids)
      .where.not(event_id: ParticipantEvent.unclaimed_with_email(address).where(status: ParticipantEvent::INACTIVE_STATUSES).select(:event_id))
  end

  # Registrations events made for this person's address that they haven't opened
  # and could start now, with or without a working invitation link.
  def registrations_to_open
    ParticipantEvent.unclaimed_with_email(user&.email || email).where(status: %i[invited in_progress])
      .where.not(event_id: event_ids).order(:created_at).reject(&:onboarding_held?)
  end

  # Events that may appear on the public profile: fully registered, actually
  # checked in on site, and the event has already ended. Upcoming events are
  # never shown publicly — a profile must not reveal where a (mostly minor)
  # participant will be.
  def public_profile_eligible_participant_events
    participant_events
      .complete
      .joins(:event)
      .where(events: { ends_at: ..Time.current })
      .where(id: Scan.for_check_in.select(:participant_event_id))
      .order("events.starts_at DESC")
  end

  # The eligible set minus events the participant chose to hide.
  def public_profile_participant_events
    public_profile_eligible_participant_events.where(hidden_from_public_profile: false)
  end

  # Staffing comes from the linked user's event role assignments rather than a
  # participant_event. The same privacy rule applies — only events that have
  # already ended may appear. Staff don't check in through scans, so the role
  # assignment itself qualifies, once the person has confirmed it if somebody
  # else gave it to them.
  def public_profile_eligible_staff_role_assignments
    return EventRoleAssignment.none if user_id.blank?

    EventRoleAssignment
      .where(user_id: user_id, pending_acceptance: false)
      .joins(:event)
      .where(events: { ends_at: ..Time.current })
  end

  # Distinct staffed events minus the ones hidden from the profile. A user can
  # hold several roles on one event, so visibility is per event: it shows
  # unless every assignment for that event is hidden.
  def public_profile_staff_events
    Event
      .where(id: public_profile_eligible_staff_role_assignments
        .where(hidden_from_public_profile: false)
        .select(:event_id))
      .order(starts_at: :desc)
  end

  # The registration a "Connect Slack" link is signed for; the OAuth callback
  # invites to that event's channel. Prefers the live or soonest upcoming event
  # the participant is still going to, then the most recent one that ended.
  # Withdrawn and rejected registrations count only when there's nothing else,
  # so linking Slack still works for them.
  def slack_connect_participant_event
    registrations = participant_events.includes(:event).to_a
    active = registrations.reject { |pe| pe.withdrawn? || pe.rejected? }
    registrations = active if active.any?

    ended, current = registrations.partition { |pe| pe.event.phase_at == :ended }
    current.min_by { |pe| slack_connect_rank(pe) } || ended.max_by { |pe| pe.event.ends_at }
  end

  # Verified through Hack Club Auth identity verification.
  def hca_verified?
    user&.hca_verified? || false
  end

  # Whether the headshot can safely be rendered as a variant. Attached is not
  # enough: see DecodableImageAttachment.
  def headshot_displayable?
    displayable_image?(headshot)
  end

  PUBLIC_PROFILE_NAMELESS = "Hack Clubber"

  # The name on the public profile. Never the legal name: that one was given
  # for registration, and only the person themselves can choose to publish it.
  def public_profile_display_name
    public_profile_name.presence || preferred_name.presence || PUBLIC_PROFILE_NAMELESS
  end

  # The photo shown on the public profile: the participant's uploaded photo,
  # falling back to the official event headshot.
  def public_profile_display_photo
    return public_profile_photo if public_profile_photo.attached?

    headshot if headshot.attached?
  end

  # For a registration at +event+ that has just moved from this record to
  # +other+, so siblings there stay grouped. This record leaves the group unless
  # it is still with one of them at another event: a group that holds someone who
  # isn't at the event is one its staff can't change (SiblingGroup#reaches_beyond?).
  def carry_sibling_groups_to(other, event)
    sibling_memberships.reload.each do |membership|
      group = membership.sibling_group
      next if other.sibling_memberships.exists?(sibling_group_id: group.id)

      siblings_registered = ParticipantEvent.where(participant_id: group.sibling_memberships.where.not(participant_id: id).select(:participant_id))
      next unless siblings_registered.where(event_id: event.id).exists?

      if siblings_registered.where(event_id: participant_events.select(:event_id)).exists?
        other.sibling_memberships.create!(sibling_group: group)
      else
        membership.update!(participant: other)
      end
    end
  end

  # The end of #take_over_registration!: nothing is registered on this row any
  # more, so what still points at it follows the registration and it goes.
  def discard_after_takeover_by(owner)
    sibling_memberships.each do |membership|
      next if owner.sibling_memberships.exists?(sibling_group_id: membership.sibling_group_id)

      membership.update!(participant: owner)
    end
    Ticket.where(subject: self).update_all(subject_id: owner.id)
    EmailLog.where(emailable: self).update_all(emailable_id: owner.id)

    reload.destroy!
  end

  private

  # An older record may not pass today's validations, and that shouldn't stop
  # someone registering, so then it is left as it is.
  def fill_in_from(invited)
    known = invited.slice(*INVITED_DETAILS).reject { |_field, value| self.class.name_placeholder?(value) }
    fills = blank_attributes_only(known)

    return if update(fills)

    # A supplied value that isn't accepted here, such as a phone number an
    # import gave both them and their guardian, is left out on its own.
    restore_attributes(errors.attribute_names.map(&:to_s) & fills.keys)
    restore_attributes unless save
  end

  def known_legal_names
    [ legal_first_name, legal_last_name ].reject { |name| self.class.name_placeholder?(name) }
  end

  def travel_calendar_event_ids
    ParticipantEvent.where(participant_id: id).distinct.pluck(:event_id)
  end

  def participant_events_to_update
    participant_events.to_a
  end

  # The only participant attributes rendered on wallet passes (see
  # Passkit::EventTicket and GoogleWallet::EventTicket). Onboarding autosaves
  # touch address/phone/etc constantly; those must not fan out a pass-update
  # job per event.
  WALLET_PASS_ATTRIBUTES = %w[
    legal_first_name legal_last_name preferred_name email tshirt_size
  ].freeze

  def wallet_pass_relevant_change?
    saved_changes.keys.intersect?(WALLET_PASS_ATTRIBUTES)
  end

  def touch_participant_events
    participant_events.touch_all
  end

  def sync_registration_statuses
    return if SyncsRegistration.suspended?

    participant_events.find_each { |participant_event| participant_event.sync_status!(cause: :data_changed) }
  end

  # An adult is marked free to leave alone (SafeguardingInfo's adult
  # defaults). A birthday corrected to a minor's takes that back: it was never
  # a guardian's answer. A freedom waiver a guardian signed stands.
  def clear_adult_freedoms
    previously = Participant.new(date_of_birth: date_of_birth_before_last_save)

    participant_events.includes(:event, :safeguarding_info).each do |participant_event|
      info = participant_event.safeguarding_info
      next unless info && participant_event.requires_guardian?
      next if ParticipantEvent.new(event: participant_event.event, participant: previously).requires_guardian?
      next if participant_event.freedom_waiver_signed?

      info.update!(can_leave_unaccompanied: false, freedom_waiver_granted: false)
    end
  end

  # Most- to least-committed registration.
  SLACK_CONNECT_STATUS_ORDER = %w[complete awaiting_guardian in_progress invited withdrawn rejected].freeze

  # Sort key for #slack_connect_participant_event. A registration the person
  # has actually taken up beats one they were only invited to, so an untouched
  # import for a sooner event can't win. Then the live or soonest upcoming
  # event. An event with a start date but no end date never leaves :live, so
  # once its start has passed it sorts with the undated ones rather than
  # beating a real upcoming event on a start date from years ago.
  def slack_connect_rank(participant_event)
    event = participant_event.event
    dated = event.starts_at.present? && (event.ends_at.present? || !event.starts_at.past?)

    [ SLACK_CONNECT_STATUS_ORDER.index(participant_event.status) || SLACK_CONNECT_STATUS_ORDER.size,
      dated ? 0 : 1,
      event.starts_at.to_i ]
  end

  def invite_to_slack_channels
    participant_events.complete.joins(:event).where.not(events: { slack_channel_id: [ nil, "" ] }).pluck(:id).each do |participant_event_id|
      InviteToEventSlackChannelJob.perform_later(participant_event_id)
    end
  end

  def move_invitations_to_new_email
    from, to = saved_change_to_email
    # Once there's an account, only an address it has had is known to be this
    # person's. Any other one was typed onto the record, and an invitation sent
    # there may be somebody else's, whoever is replacing it now.
    return if user && [ user.email, user.previous_email_at_sign_in ].exclude?(from)

    Invitation.follow_email_change!(from: from, to: to, event_ids: participant_events.pluck(:event_id))
  end

  def email_differs_from_guardians
    return if email.blank? || new_record?

    conflict = guardians.where("LOWER(guardians.email) = ?", email.strip.downcase).exists?
    return unless conflict

    errors.add(:email, "cannot be the same as a parent or guardian's email address")
  end

  def public_profile_name_is_chosen
    return if public_profile_name.present? || preferred_name.present?

    errors.add(:public_profile_name, "is needed: choose the name to show on your page")
  end

  def phone_differs_from_guardians
    return if phone.blank? || new_record?
    return unless guardians.where(phone: phone).exists?

    errors.add(:phone, "cannot be the same as a parent or guardian's phone number")
  end

  # Blank becomes nil: the profile form posts "" for the slug while the
  # profile is off, and the unique index only lets one row hold "".
  def normalize_public_profile_slug
    self.public_profile_slug = public_profile_slug.to_s.strip.downcase.presence
  end

  def generate_public_profile_slug
    base = public_profile_display_name.downcase
      .gsub(/[^a-z0-9\s-]/, "")
      .strip
      .gsub(/[\s-]+/, "-")
      .first(30)
      .delete_suffix("-")
    base = "participant" if base.length < 3

    candidate = base
    suffix = 1
    while Participant.where(public_profile_slug: candidate).where.not(id: id).exists?
      suffix += 1
      candidate = "#{base}-#{suffix}"
    end

    self.public_profile_slug = candidate
  end

  def headshot_content_type
    return unless headshot.attached?

    unless headshot.content_type.in?(%w[image/jpeg image/png image/webp])
      errors.add(:headshot, "must be a JPEG, PNG, or WebP image")
    end

    if headshot.blob.byte_size > 10.megabytes
      errors.add(:headshot, "must be less than 10MB")
    end

    validate_decodable_image(:headshot)
  end

  def public_profile_photo_content_type
    return unless public_profile_photo.attached?

    unless public_profile_photo.content_type.in?(%w[image/jpeg image/png image/webp])
      errors.add(:public_profile_photo, "must be a JPEG, PNG, or WebP image")
    end

    if public_profile_photo.blob.byte_size > 10.megabytes
      errors.add(:public_profile_photo, "must be less than 10MB")
    end

    validate_decodable_image(:public_profile_photo)
  end
end
