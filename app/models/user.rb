class User < ApplicationRecord
  # The old admin UI toggle, retired with that UI. Ignored until the column
  # is dropped in a follow-up, so pods on the previous release keep working
  # during the rollout.
  self.ignored_columns += [ "admin_console_beta" ]

  include NormalizesPhoneNumbers
  include DecodableImageAttachment
  include TrigramSearchable

  # Backed by index_users_on_search_document; see TrigramSearchable.
  trigram_searchable :name, :display_name, :email

  self.implicit_order_column = "created_at"

  has_paper_trail ignore: [
    :oidc_claims, :remember_created_at, :session_version,
    :sign_in_count, :current_sign_in_at, :last_sign_in_at,
    :current_sign_in_ip, :last_sign_in_ip
  ]

  devise :rememberable, :trackable, :omniauthable, omniauth_providers: [ :hack_club ]

  enum :global_role, { no_role: "none", global_admin: "global_admin", read_only: "read_only" }, default: :no_role

  # Event roles whose day-to-day work includes the support inbox. Limited is
  # deliberately absent: an SMS ticket is keyed by the sender's phone number,
  # and threads carry guardians' contact details too, neither of which that
  # role may see (see EventRoleAssignment::PII_RESTRICTED_ROLES).
  SUPPORT_ROLES = %w[event_admin ops].freeze

  # Event roles that get invited to the Slack channel where event admins ask
  # questions about Attend. Limited and read-only staff are deliberately left
  # out; series owners and organizers count too, as they act as event admins,
  # and so do global admins, who answer the questions.
  ADMIN_HELP_CHANNEL_ROLES = %w[event_admin ops safeguarding_lead].freeze

  # Event roles that can use the admin (see #admin?). Read-only staff on an
  # event can't; the global read-only role can, as it covers every event.
  ADMIN_EVENT_ROLES = %w[event_admin ops limited safeguarding_lead].freeze

  after_commit :invite_to_admin_help_channel, on: %i[create update],
    if: -> { saved_change_to_global_role? && global_admin? }
  after_commit :invite_to_org_support_channel, on: %i[create update],
    if: -> { saved_change_to_global_role? && !no_role? }

  # `oidc_claims` holds PII straight from Hack Club Auth (phone number,
  # birthdate, home address). Encrypting the whole jsonb blob works because the
  # Active Record encryption envelope is itself JSON, so it round-trips through
  # a jsonb column untouched — no custom serializer needed. `phone_number` is
  # the copy `backfill_contact_from_claims!` makes of the same phone, so it gets
  # the same treatment. Neither is queried by value, hence non-deterministic.
  encrypts :oidc_claims
  encrypts :phone_number

  # A plain, indexed copy of the Slack ID inside the claims, so lookups by it
  # don't have to decrypt every row. See verified_slack_id_from. Runs on every
  # save, not just when the claims change, so a copy left stale by a write
  # that skipped this callback heals on that person's next sign-in or save.
  before_save :sync_verified_slack_id

  # Access to reports to HQ only means something on a global admin. Clear it
  # when the role goes, so promoting someone again later doesn't quietly bring
  # back access granted years earlier.
  before_save -> { self.incident_reports_access = false }, unless: :global_admin?

  normalizes_phone_number :phone_number
  # Guarded on `_changed?`: sign-in refreshes claims through `user.update`,
  # and a pre-existing bad number must never block that.
  validates :phone_number, e164_phone: true, allow_blank: true, if: :phone_number_changed?

  has_one_attached :avatar

  attr_accessor :previous_email_at_sign_in

  ALLOWED_AVATAR_CONTENT_TYPES = %w[image/jpeg image/pjpeg image/png image/gif image/webp].freeze

  validate :acceptable_avatar

  has_many :event_role_assignments, dependent: :destroy
  has_many :assigned_events, through: :event_role_assignments, source: :event
  has_many :series_role_assignments, dependent: :destroy
  has_many :slack_channel_invites, dependent: :nullify
  has_many :event_series, through: :series_role_assignments
  has_one :participant
  has_one :guardian
  belongs_to :person, optional: true
  has_many :reported_incidents, class_name: "Incident", foreign_key: "reported_by_user_id"
  has_many :authored_notes, class_name: "Note", foreign_key: "author_user_id"
  has_many :mobile_tokens, dependent: :destroy
  has_many :push_tokens, dependent: :destroy
  has_many :passports, dependent: :destroy
  has_many :training_enrollments, dependent: :destroy
  has_many :training_badge_awards, dependent: :destroy
  has_many :training_course_invitations, dependent: :destroy
  has_many :training_disclosures, dependent: :destroy
  has_one :staff_profile, dependent: :destroy
  has_many :background_checks, dependent: :destroy
  # Replaced by staff_profile; the table goes in a follow-up release.
  has_one :training_profile, dependent: :destroy
  # The database nullifies these when a user goes; the privacy hub erases
  # them along with the user.
  has_many :visa_letter_applications
  has_many :event_volunteers, dependent: :destroy
  # API tokens name their creator, and each kind survives that person
  # differently. Event and series keys belong to the event or series and keep
  # working with a null creator (though taking someone off the event or series
  # revokes theirs: EventRoleAssignment#remove!); a global key's authority *is* its owner's
  # global-admin status (re-checked per request), so it goes with them. The
  # matching ON DELETE actions are on the foreign keys too — these are what
  # make `user.destroy` work, the FKs are the backstop.
  has_many :event_api_tokens, dependent: :nullify
  has_many :series_api_tokens, dependent: :nullify
  has_many :global_api_tokens, dependent: :destroy
  # A reader outlives the people named on it, but stops scanning without an
  # operator (Reader#suspension_reason).
  has_many :operated_readers, class_name: "Reader", foreign_key: :operator_id, inverse_of: :operator, dependent: :nullify
  has_many :paired_readers, class_name: "Reader", foreign_key: :paired_by_id, inverse_of: :paired_by, dependent: :nullify
  has_many :revoked_readers, class_name: "Reader", foreign_key: :revoked_by_id, inverse_of: :revoked_by, dependent: :nullify
  has_many :requested_registration_change_requests,
    class_name: "RegistrationChangeRequest",
    foreign_key: :requested_by_id,
    dependent: :destroy
  has_many :resolved_registration_change_requests,
    class_name: "RegistrationChangeRequest",
    foreign_key: :resolved_by_id,
    dependent: :nullify

  validates :email, presence: true, uniqueness: true

  # Devise keeps this in the session cookie and turns the cookie away once it
  # no longer matches, so a new session_version ends every session there is.
  def authenticatable_salt
    session_version
  end

  # For the first sign-in since versions were recorded: from here on, cookies
  # from before it are no longer good.
  def ensure_session_version!
    update_columns(session_version: SecureRandom.hex(16)) if session_version.blank?
  end

  # Signs this person out everywhere: every browser, every phone (which stops
  # getting notifications too, until the app registers again), and every app
  # connected through MCP. Their roles stay as they are.
  def end_all_sessions!
    transaction do
      update_columns(session_version: SecureRandom.hex(16), updated_at: Time.current)
      mobile_tokens.where(revoked_at: nil).update_all(revoked_at: Time.current)
      push_tokens.destroy_all
      [ Toolchest::OauthAccessToken, Toolchest::OauthAccessGrant ].each do |credentials|
        credentials.where(resource_owner_id: id.to_s, revoked_at: nil).update_all(revoked_at: Time.current)
      end
    end
    ActionCable.server.remote_connections.where(current_user: self).disconnect
  end

  def global_admin?
    global_role == "global_admin"
  end

  # Reports to HQ at /admin/incidents (the public form, S0/S1 log entries,
  # their comments and the fire department post) are confidential, so being a
  # global admin isn't enough: each one is picked by hand with the
  # incident_reports_access switch on their user page. The global read-only
  # role never gets them.
  def incident_reports_access?
    global_admin? && super
  end

  # The global read-only role: read_only on every event, without an
  # EventRoleAssignment on any of them. It can open any event and look at what
  # an event-level read_only assignment can, and change nothing; the global
  # pages (users, bans, settings) stay with global admins.
  def global_read_only?
    global_role == "read_only"
  end

  # What someone else added them to that they haven't confirmed yet (see
  # AwaitsAcceptance).
  def places_to_confirm
    [ event_role_assignments.unconfirmed.includes(:event), series_role_assignments.unconfirmed.includes(:event_series),
      event_volunteers.unconfirmed.includes(:event) ].flat_map(&:to_a)
  end

  # Every Participant row that is this person, not just the one `participant`
  # points at. `participants.user_id` is only filled in when someone runs
  # through onboarding, so an imported row keeps a null there — and when an
  # admin later corrects a typo'd import address, the registrations end up on
  # one row while the shell built at first sign-in holds the account link.
  # Matching on the address as well is what stops admin pages reporting that an
  # account has never registered for anything.
  def participant_records
    scope = Participant.where(user_id: id)
    return scope if email.blank?

    scope.or(Participant.where("LOWER(participants.email) = ?", email.downcase))
  end

  # Whether `participant` is this person's own record, for rules that keep staff
  # from handling their own registration. An imported or invited one has no
  # account until they open onboarding, so that is matched on every address
  # known to be theirs.
  def own_participant_record?(participant)
    return participant.user_id == id if participant.user_id.present?

    addresses = [ email, oidc_claims.to_h["email"], *person&.email_addresses&.pluck(:address),
      *Participant.where(user_id: id).pluck(:email) ]
    addresses.map { |address| EmailAddress.normalize(address) }.compact_blank
      .include?(EmailAddress.normalize(participant.email_in_database || participant.email))
  end

  # Whether working on `participant` as staff would mean deciding about their
  # own registration, such as who consents for them. Another admin does that.
  def staffing_own_registration?(participant)
    !global_admin? && own_participant_record?(participant)
  end

  # A role assigned on the event wins; global read-only staff otherwise hold
  # read_only on it.
  def role_for_event(event)
    event_role_assignments.find_by(event: event)&.role || ("read_only" if global_read_only?)
  end

  # Every event role this user holds on the event, counting global read-only
  # as read_only. Series membership is not a role here; callers that let it
  # in check series_member_for_event? themselves.
  def event_roles_for(event)
    return [] unless event

    roles = event_role_assignments.where(event: event).pluck(:role)
    global_read_only? ? roles | [ "read_only" ] : roles
  end

  # Whether the user holds any role on the event, global read-only included.
  def any_event_role_for?(event)
    return false unless event

    global_read_only? || event_role_assignments.exists?(event: event)
  end

  def can_access_event?(event)
    global_admin? || any_event_role_for?(event) || series_member_for_event?(event)
  end

  # can_access_event? minus the read-only role: whether this person may change
  # anything on the event at all. Read-only staff can look, and that's it.
  def can_change_event?(event)
    global_admin? ||
      event_role_assignments.where(event: event).where.not(role: :read_only).exists? ||
      series_member_for_event?(event)
  end

  # The event roles that may see the event's participants. read_only is left
  # out: it opens the event itself, not the people registered for it.
  PARTICIPANT_VIEWER_ROLES = %w[event_admin ops limited safeguarding_lead].freeze

  # Whether this user may see who is registered for the event. Narrower than
  # can_access_event?, which lets read-only staff in as well. What they may see
  # of each person is still up to can_view_participant_pii? and the policies.
  def can_view_participants?(event)
    return true if global_admin?
    return false unless event

    event_role_assignments.exists?(event: event, role: PARTICIPANT_VIEWER_ROLES) ||
      series_member_for_event?(event)
  end

  # The events whose participants this user may see, for scoping a query that
  # spans events: can_view_participants? as a relation.
  def participant_viewer_events
    return Event.all if global_admin?

    Event.where(id: event_role_assignments.where(role: PARTICIPANT_VIEWER_ROLES).select(:event_id))
         .or(Event.where(event_series_id: series_role_assignments.select(:event_series_id)))
  end

  # The events this user is an event admin on: event_admin_for? as a relation.
  def event_admin_events
    return Event.all if global_admin?

    Event.where(id: event_role_assignments.where(role: :event_admin).select(:event_id))
         .or(Event.where(event_series_id: series_role_assignments.select(:event_series_id)))
  end

  # Series members act as event admins on every event in their series.
  def series_member_for_event?(event)
    event.event_series_id.present? &&
      series_role_assignments.exists?(event_series_id: event.event_series_id)
  end

  def series_member_for?(series)
    series_role_assignments.exists?(event_series: series)
  end

  def series_owner_for?(series)
    global_admin? || series_role_assignments.exists?(event_series: series, role: :owner)
  end

  # Raised when a Hack Club account signs in with an address stored on an
  # Attend account that belongs to a different Hack Club account.
  class HackClubAccountMismatch < StandardError; end

  # The Attend account a Hack Club account signs in to: the one holding its id,
  # or the one with its (normalized) email if no Hack Club account has signed in
  # to that yet, e.g. one made by a staff invitation. An address can pass to
  # someone else once its owner moves to a new one, and Attend keeps the old
  # one until the owner next signs in, so the id decides when there is one.
  def self.find_for_hack_club_account(account_id, email)
    user = find_by(hack_club_account_id: account_id) if account_id.present?
    user ||= find_by(email: email) if email.present?
    return user if user.nil? || user.hack_club_account_id.blank? || user.hack_club_account_id == account_id

    Rails.logger.warn "[OIDC] Refusing sign-in: address belongs to user #{user.id}, who has another Hack Club account"
    raise HackClubAccountMismatch
  end

  def self.from_omniauth(auth)
    Rails.logger.info "[OIDC] Auth UID: #{auth.uid}"
    if Rails.env.development?
      Rails.logger.debug "[OIDC] Auth info: #{auth.info.to_h}"
      Rails.logger.debug "[OIDC] Auth extra.raw_info: #{auth.extra&.raw_info}"
    end

    # Devise downcases and strips the stored email (case_insensitive_keys /
    # strip_whitespace_keys), so the lookup must use the same normalization
    # or a mixed-case address from HCA misses the existing row.
    email = auth.info.email.to_s.strip.downcase.presence

    user = find_for_hack_club_account(auth.uid, email)

    display_name = auth.info.name.presence ||
                   [ auth.info.first_name, auth.info.last_name ].compact.join(" ").presence ||
                   email&.split("@")&.first

    oidc_claims = extract_oidc_claims(auth).deep_stringify_keys
    if Rails.env.development?
      Rails.logger.debug "[OIDC] Extracted claims: #{oidc_claims}"
    else
      Rails.logger.info "[OIDC] Extracted claim keys: #{oidc_claims.keys}"
    end

    if user
      attrs = {
        hack_club_account_id: auth.uid,
        name: display_name || user.name,
        oidc_claims: keep_claims_not_granted(oidc_claims, user.oidc_claims, auth)
      }
      if email && user.claim_email!(email)
        attrs[:email] = email
      end
      previous_email = user.email
      success = user.update(attrs)
      Rails.logger.info "[OIDC] Update success: #{success}, errors: #{user.errors.full_messages}" unless success
      if success && user.saved_change_to_email?
        user.previous_email_at_sign_in = previous_email
      end
    else
      begin
        user = create!(
          hack_club_account_id: auth.uid,
          email: email,
          name: display_name,
          oidc_claims: oidc_claims
        )
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
        # Duplicate concurrent callbacks for a brand-new user both miss the
        # find_by above and both insert; the loser lands here. The winning
        # row was written by the same sign-in, so just use it.
        user = find_for_hack_club_account(auth.uid, email)
        raise e unless user
      end
    end

    user.reload
    user.sync_slack_id_to_participant
    user.sync_email_to_participant
    user.backfill_contact_from_claims!
    user
  end

  # The claims behind the scopes only the visa letter pages ask for (see
  # `extra_scopes` in config/initializers/devise.rb). "address" is the one
  # address older sign-ins kept.
  CLAIMS_BY_EXTRA_SCOPE = {
    "address" => %w[addresses address],
    "legal_name" => %w[legal_first_name legal_last_name]
  }.freeze

  # A sign-in that wasn't granted one of those scopes keeps what an earlier
  # one brought in for it. This goes by the scopes HCA granted, not by which
  # claims came back: HCA leaves out an empty list of addresses, so someone
  # who has deleted them all mustn't keep the old ones.
  def self.keep_claims_not_granted(claims, previous, auth)
    granted = auth.extra&.scope.to_s.split
    kept = CLAIMS_BY_EXTRA_SCOPE.reject { |scope, _| granted.include?(scope) }.values.flatten
    claims.merge((previous || {}).to_h.stringify_keys.slice(*kept))
  end

  # A row created by an admin adding someone by email (staff, series member,
  # or global role) before that person has ever signed in. It exists only to
  # hold role assignments until the person's first sign-in links it up.
  def placeholder_account?
    hack_club_account_id.blank? && sign_in_count.zero?
  end

  # Whether this account may take `new_email` at sign-in. The email can
  # already belong to another User row: admins grant access by email, which
  # creates a placeholder account holding the role assignments. Someone who
  # already had an account under an older email resolves to it by
  # hack_club_account_id at sign-in, stranding the placeholder — and the
  # placeholder's row makes the email update fail uniqueness, silently
  # pinning the stale address AND the whole claims refresh. Absorb the
  # placeholder so its access follows the person onto their real account.
  def claim_email!(new_email)
    other = User.where.not(id: id).find_by(email: new_email)
    return true if other.nil?

    unless other.placeholder_account?
      Rails.logger.warn "[OIDC] Not updating email for user #{id}: address already belongs to active user #{other.id}"
      return false
    end

    absorb_placeholder!(other)
    true
  rescue => e
    Rails.logger.error "[OIDC] Failed to absorb placeholder user #{other&.id} into #{id}: #{e.class} - #{e.message}"
    Sentry.capture_exception(e) if defined?(Sentry)
    false
  end

  GLOBAL_ROLE_RANK = { "no_role" => 0, "read_only" => 1, "global_admin" => 2 }.freeze

  def absorb_placeholder!(placeholder)
    raise ArgumentError, "refusing to absorb a non-placeholder account" unless placeholder.placeholder_account?

    # requires_new so a failure rolls the merge back even when an outer
    # transaction is open (claim_email! rescues and continues sign-in).
    transaction(requires_new: true) do
      placeholder.event_role_assignments.each do |assignment|
        if EventRoleAssignment.exists?(user_id: id, event_id: assignment.event_id, role: assignment.role)
          assignment.destroy!
        else
          assignment.update!(user: self)
        end
      end

      placeholder.series_role_assignments.each do |assignment|
        if SeriesRoleAssignment.exists?(user_id: id, event_series_id: assignment.event_series_id)
          assignment.destroy!
        else
          assignment.update!(user: self)
        end
      end

      placeholder.event_volunteers.each do |volunteer|
        if EventVolunteer.exists?(user_id: id, event_id: volunteer.event_id)
          volunteer.destroy!
        else
          volunteer.update!(user: self)
        end
      end

      # Training an admin credited, or invited them to, before this person
      # first signed in.
      placeholder.training_badge_awards.update_all(user_id: id)
      placeholder.training_course_invitations.each do |invitation|
        if TrainingCourseInvitation.exists?(user_id: id, training_course_id: invitation.training_course_id)
          invitation.destroy!
        else
          invitation.update!(user: self)
        end
      end

      if GLOBAL_ROLE_RANK.fetch(placeholder.global_role, 0) > GLOBAL_ROLE_RANK.fetch(global_role, 0)
        self.global_role = placeholder.global_role
        # Skip validations: sign-in must not be blocked by unrelated
        # pre-existing invalid data on this account.
        save!(validate: false)
      end

      placeholder.reload.destroy!
    end
  end

  # The Slack id from the last sign-in, when the linked participant doesn't
  # carry it yet. nil when there's nothing to sync.
  #
  # `target` is which of this account's participant rows is being asked
  # about. One account can end up linked to more than one row (duplicates
  # from a corrected import), and #participant only ever names one of them,
  # so a caller working on a particular row passes it.
  def pending_participant_slack_id(target = participant)
    slack_id = oidc_claims&.dig("slack_id")
    return if slack_id.blank?
    return unless target.present? && target.user_id == id
    return if target.slack_user_id == slack_id

    slack_id
  end

  def sync_slack_id_to_participant(target = participant)
    slack_id = pending_participant_slack_id(target)
    return if slack_id.blank?

    # Skip validations: this is a system sync, and pre-existing invalid data on
    # the participant (e.g. a legacy phone number) must not block sign-in.
    target.slack_user_id = slack_id
    target.save!(validate: false)
  end

  # A Hack Club Auth email change lands on the User row at sign-in; the linked
  # participant must follow, or every mailer and export keeps using the old
  # address indefinitely.
  def sync_email_to_participant
    return if email.blank?
    return unless participant.present?
    return if participant.email == email

    # Skip validations: this is a system sync, and pre-existing invalid data on
    # the participant (e.g. a legacy phone number) must not block sign-in.
    participant.email = email
    participant.save!(validate: false)
  end

  # Seed the editable profile fields from Hack Club OAuth, without clobbering a
  # value the user has set manually.
  def backfill_contact_from_claims!
    updates = {}
    updates[:slack_user_id] = oidc_claims["slack_id"] if slack_user_id.blank? && oidc_claims["slack_id"].present?
    if phone_number.blank? && (claimed_phone = PhoneNormalizer.normalize(oidc_claims["phone_number"]))
      updates[:phone_number] = claimed_phone
    end
    return if updates.empty?

    # `update_columns` would bypass the encrypting type and write the phone
    # number as plaintext. Validations are skipped instead, so pre-existing
    # invalid data (e.g. a stale avatar) can't block sign-in.
    assign_attributes(updates)
    save(validate: false)
  end

  # The SQL side of #incident_reports_access?.
  def self.with_incident_reports_access
    where(global_role: "global_admin", incident_reports_access: true)
  end

  # Global admins, plus anyone with at least one Event.admin_help_events_for
  # event (the rule lives there, shared with the support bot's user lookup).
  def self.admin_help_channel_members
    where(global_role: "global_admin")
      .or(where(Event.admin_help_events_for(arel_table[:id]).arel.exists))
  end

  # Every kind of admin: global admins and global read-only users, plus anyone
  # holding any event or series role (limited and read-only included) on an
  # Event.org_support_events_for event.
  def self.org_support_channel_members
    where(global_role: %w[global_admin read_only])
      .or(where(Event.org_support_events_for(arel_table[:id]).arel.exists))
  end

  def self.extract_oidc_claims(auth)
    raw = auth.extra&.raw_info&.to_h&.with_indifferent_access || {}

    # Handle both OIDC format and HCA API format
    if raw["identity"]
      # HCA API format
      identity = raw["identity"].with_indifferent_access
      {
        given_name: identity["first_name"] || raw["given_name"] || auth.info.first_name,
        family_name: identity["last_name"] || raw["family_name"] || auth.info.last_name,
        legal_first_name: identity["legal_first_name"],
        legal_last_name: identity["legal_last_name"],
        preferred_name: identity["first_name"] || raw["nickname"] || raw["given_name"],
        email: identity["primary_email"] || raw["email"] || auth.info.email,
        phone_number: raw["phone"] || raw["phone_number"] || identity["phone"] || identity["phone_number"] || auth.info.phone,
        birthdate: identity["birthday"] || raw["birthdate"],
        # Every address, as HCA lists them: #hack_club_auth_addresses puts the primary first.
        addresses: identity["addresses"]&.map { |address| address.slice("id", "line_1", "line_2", "city", "state", "postal_code", "country", "primary") } ||
          oidc_addresses(raw["address"]),
        slack_id: identity["slack_id"],
        verification_status: identity["verification_status"],
        ysws_eligible: identity["ysws_eligible"],
        groups: raw["groups"]
      }.compact
    else
      # OIDC format
      {
        given_name: raw["given_name"] || auth.info.first_name,
        family_name: raw["family_name"] || auth.info.last_name,
        preferred_name: raw["nickname"] || raw["given_name"],
        email: raw["email"] || auth.info.email,
        phone_number: raw["phone"] || raw["phone_number"] || auth.info.phone,
        birthdate: raw["birthdate"],
        addresses: oidc_addresses(raw["address"]),
        slack_id: raw["slack_id"],
        verification_status: raw["verification_status"],
        ysws_eligible: raw["ysws_eligible"],
        groups: raw["groups"]
      }.compact
    end
  end

  # OIDC's standard address claim, as a list of one in HCA's shape, so
  # "addresses" holds one kind of address whichever format signed them in.
  def self.oidc_addresses(address)
    return nil unless address.is_a?(Hash)

    address = { "line_1" => address["street_address"], "city" => address["locality"], "state" => address["region"],
      "postal_code" => address["postal_code"], "country" => address["country"] }.compact_blank
    [ address ] if address.any?
  end

  # The mailing addresses on the account in Hack Club Auth, primary first: the
  # one place that decides the order, so the visa letter form and onboarding
  # agree on which is primary. Sign-ins from before Attend kept every address
  # have only the primary one, as "address", in HCA's shape or OIDC's
  # (street_address, locality, region). Once a sign-in has the list, it's the
  # list, even empty: the old one may since have been removed.
  def hack_club_auth_addresses
    claims = (oidc_claims || {}).to_h.stringify_keys
    addresses = Array.wrap(claims.key?("addresses") ? claims["addresses"] : claims["address"].presence)
    primary, others = addresses.map { |address| address.to_h.stringify_keys }.partition { |address| address["primary"] }
    primary + others
  end

  # The claim name the attend-self-serve-events entitlement is exposed to
  # Attend's app under in the HCA directory. Holders may create standalone
  # events and use the admin before they staff anything. It's an HQ staff
  # entitlement, so holders count as #admin? in full: ban and maintenance
  # exemptions and MCP included (with no events, MCP just has nothing to show).
  SELF_SERVE_EVENTS_GROUP = "attend-self-serve-events".freeze

  # HCA directory entitlements this person held at their last sign-in, as the
  # claim names they're exposed to Attend under. Read from the `groups` claim
  # Hack Club Auth sends with the `groups` scope; only entitlements wired to
  # Attend's app appear, and losing one takes effect at the next sign-in.
  def hca_groups
    Array((oidc_claims || {})["groups"])
  end

  def self_serve_event_creator?
    hca_groups.include?(SELF_SERVE_EVENTS_GROUP)
  end

  # Identity-verified through Hack Club Auth (same signal the admin UI shows).
  def hca_verified?
    (oidc_claims || {})["verification_status"] == "verified"
  end

  def admin?
    global_admin? ||
      global_read_only? ||
      self_serve_event_creator? ||
      event_role_assignments.exists?(role: ADMIN_EVENT_ROLES) ||
      series_role_assignments.exists?
  end

  # Whether this user's admin access still has work behind it: a global or
  # series role, or an admin role on an event that hasn't ended. Someone whose
  # only admin roles are on finished events keeps their access, but signing in
  # as a participant should land them on their own dashboard, not the admin.
  def admin_for_current_events?
    global_admin? ||
      global_read_only? ||
      series_role_assignments.exists? ||
      event_role_assignments.where(role: ADMIN_EVENT_ROLES).joins(:event).merge(Event.not_ended).exists?
  end

  # Whether this user is registered for an event that hasn't ended yet, so the
  # admin can offer a way across to their own participant dashboard. Reads the
  # same `participant` row /dashboard does; withdrawn and rejected
  # registrations don't count.
  def participant_in_upcoming_events?
    return false unless participant

    participant.participant_events
      .where.not(status: %w[withdrawn rejected])
      .joins(:event).merge(Event.not_ended)
      .exists?
  end

  # Whether this user may see participants' identifying details: exact dates of
  # birth, home addresses, phone numbers, and the contact details of the people
  # around them (guardians and emergency contacts). A participant's own email
  # address is not gated. False only for someone whose access comes entirely from
  # PII-restricted roles (see EventRoleAssignment::PII_RESTRICTED_ROLES) —
  # holding any other role on the event in question restores the full view. Pass
  # that event wherever there is one: what someone holds elsewhere says nothing
  # about the people here. With no event it answers for any event they work on,
  # which is not enough to show a participant's details. Fails closed for a user
  # with no roles.
  def can_view_participant_pii?(event = nil)
    return true if global_admin?
    return true if event ? series_member_for_event?(event) : series_role_assignments.exists?

    assignments = event ? event_role_assignments.where(event: event) : event_role_assignments
    assignments.where.not(role: EventRoleAssignment::PII_RESTRICTED_ROLES).exists?
  end

  # False while a "yes" criminal-record declaration is awaiting the Hack Club
  # Safety Team's review, or was upheld (see TrainingDisclosure).
  def eligible_to_work_events?
    !training_disclosures.blocking.exists?
  end

  def safeguarding_lead_for?(event)
    global_admin? || event_role_assignments.exists?(event: event, role: :safeguarding_lead)
  end

  def event_admin_for?(event)
    global_admin? ||
      event_role_assignments.exists?(event: event, role: :event_admin) ||
      series_member_for_event?(event)
  end

  def ops_for?(event)
    global_admin? ||
      event_role_assignments.exists?(event: event, role: [ :event_admin, :ops ]) ||
      series_member_for_event?(event)
  end

  # Events where this user can work support tickets (event_admin, ops, or
  # limited, or any event in a series they belong to).
  def support_staff_event_ids
    @support_staff_event_ids ||= (
      event_role_assignments.where(role: SUPPORT_ROLES).pluck(:event_id) +
        series_event_ids
    ).uniq
  end

  def support_staff_events
    @support_staff_events ||= Event.where(id: support_staff_event_ids).to_a
  end

  # Access to the shared support queue, which holds tickets from senders we
  # can't place at any event (see TicketPolicy): global admins always, event
  # staff only while one of their events is within its support window.
  def support_inbox_triage_access?
    global_admin? ||
      event_role_assignments.where(role: SUPPORT_ROLES)
                            .joins(:event).merge(Event.within_support_window)
                            .exists? ||
      Event.within_support_window.where(id: series_event_ids).exists?
  end

  def series_event_ids
    @series_event_ids ||= Event.where(event_series_id: series_role_assignments.select(:event_series_id)).pluck(:id)
  end

  # Effective contact details: the manually-set override if present, otherwise
  # the value synced from Hack Club OAuth.
  def slack_id
    slack_user_id.presence || oidc_claims&.dig("slack_id")
  end

  # The Slack ID Hack Club Auth vouches for, ignoring the profile override —
  # anyone can type someone else's ID (or a comma-separated list) into that,
  # so it must not decide who gets invited to a channel or who a support lookup
  # says someone is. Stored upcased in `verified_slack_id`.
  def self.verified_slack_id_from(claims)
    id = claims&.dig("slack_id").to_s.strip.upcase
    id if id.match?(/\A[UW][A-Z0-9]+\z/)
  end

  # Whether this person still has to fill in, or finish, their staff profile.
  def staff_profile_incomplete?
    !staff_profile&.complete?
  end

  # The number on the staff profile comes first: it's the one this person
  # was asked for, and the one they keep up to date.
  def phone
    staff_profile&.phone_number.presence || phone_number.presence || oidc_claims&.dig("phone_number")
  end

  def display_name_or_fallback
    display_name.presence || name.presence || email.split("@").first
  end

  def initials
    display_name_or_fallback.split(/[\s_-]/).first(2).map { |w| w[0]&.upcase }.compact.join
  end

  def avatar_displayable?
    displayable_image?(avatar)
  end

  private

  # Assigning an equal value leaves the attribute clean, so a save where the
  # copy already matches writes nothing extra.
  def sync_verified_slack_id
    derived = self.class.verified_slack_id_from(oidc_claims)
    self.verified_slack_id = derived unless verified_slack_id == derived
  rescue ActiveRecord::Encryption::Errors::Decryption
    # Claims that won't decrypt must not block an unrelated save; the copy
    # stays as it is until the claims are rewritten.
  end

  def invite_to_admin_help_channel
    SyncAdminHelpSlackChannelJob.perform_later([ id ])
  end

  def invite_to_org_support_channel
    SyncOrgSupportSlackChannelJob.perform_later([ id ])
  end

  def acceptable_avatar
    return unless attachment_changes["avatar"].present?

    unless ALLOWED_AVATAR_CONTENT_TYPES.include?(avatar.content_type)
      errors.add(:avatar, "must be a JPEG, PNG, GIF, or WebP image")
      return
    end

    validate_decodable_image(:avatar)
  end
end
