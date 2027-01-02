class Event < ApplicationRecord
  include EventLocalTimes
  include WalletPassUpdatable
  include RasterizesSvgLogo
  include DecodableImageAttachment
  include TravelCalendarCacheInvalidatable
  include TrigramSearchable

  # Backed by index_events_on_search_document; see TrigramSearchable.
  trigram_searchable :name, :location_city, :location_country

  # The Airtable token is encrypted; a version would store it in plaintext.
  has_paper_trail skip: %i[airtable_api_key]

  self.implicit_order_column = "created_at"

  store_accessor :config,
    :freedom_waivers_enabled,
    :travel_enabled,
    :visa_options_enabled,
    :visa_application_url,
    :visa_letters,
    :visa_letter_deadline,
    :visa_letter_type_selection,
    :visa_letter_rejection_reasons,
    # The event's slug in Envoy, set by the import, so visas.hackclub.com's
    # old /events/:slug links find it (see VisasHostController).
    :legacy_envoy_slug,
    # A sentence on what Hack Club covers, printed on the invitation letter
    # participants download for border crossings (InvitationLetterService).
    :invitation_letter_costs,
    # Leaves the invitation letter off, for an event with no series to hide
    # it (EventSeries#hide_invitation_letter does it for a whole series).
    :hide_invitation_letter,
    :accommodation_enabled,
    :roommate_preferences_enabled,
    :guardian_invites_locked,
    :onboarding_invites_held,
    # Stops every email Attend would send for this event (see
    # ApplicationMailer#hold_mail_for_paused_event). EventSeries#emails_paused
    # does it for a whole series.
    :emails_paused,
    # Whether participants must be identity-verified with Hack Club Auth to
    # submit. On unless a global admin turns it off (see
    # #identity_verification_required?).
    :identity_verification_required,
    :nfc_badges_enabled,
    :nfc_badge_write_on_checkin_enabled,
    :groups_enabled,
    :airtable_base_id,
    # The id of whoever pasted the saved token (#airtable_sync_owner).
    :airtable_token_saved_by_id,
    :vote_event_id,
    :vote_event_slug,
    :vote_event_admin_url,
    :vote_event_gallery_url,
    :vote_event_linked_at,
    :github_linking,
    :itch_linking,
    :github_help_url,
    :itch_help_url

  after_initialize :set_default_config, if: :new_record?

  # A personal access token, from before organisers could connect Airtable
  # with OAuth (AirtableConnection). Still honoured when there's no connection.
  encrypts :airtable_api_key

  # Airtable ids/keys are copy-pasted; stray whitespace yields baffling
  # 403/404s from the API. The base id lives in the config store, which
  # `normalizes` doesn't cover, so its writer strips too.
  normalizes :airtable_api_key, :airtable_sync_source_id, :airtable_sync_table_id, with: ->(v) { v.strip.presence }

  # The URL Airtable shows when you set up a Sync API source:
  # https://api.airtable.com/v0/{baseId}/{tableIdOrName}/sync/{apiEndpointSyncId}
  AIRTABLE_SYNC_ENDPOINT = %r{\Ahttps://api\.airtable\.com/v0/(?<base>app\w+)/(?<table>[^/?#]+)/sync/(?<sync>[^/?#]+)/?\z}

  attr_reader :airtable_sync_endpoint_url_error

  # One pasted URL instead of three ids to dig out of it by hand.
  def airtable_sync_endpoint_url
    return airtable_sync_endpoint_url_error if airtable_sync_endpoint_url_error
    return if airtable_base_id.blank? || airtable_sync_table_id.blank? || airtable_sync_source_id.blank?

    "https://api.airtable.com/v0/#{airtable_base_id}/#{airtable_sync_table_id}/sync/#{airtable_sync_source_id}"
  end

  def airtable_sync_endpoint_url=(value)
    value = value.to_s.strip
    @airtable_sync_endpoint_url_error = nil
    if value.blank?
      self.airtable_base_id = self.airtable_sync_table_id = self.airtable_sync_source_id = nil
    elsif (match = AIRTABLE_SYNC_ENDPOINT.match(value))
      self.airtable_base_id = match[:base]
      self.airtable_sync_table_id = CGI.unescape(match[:table])
      self.airtable_sync_source_id = CGI.unescape(match[:sync])
    else
      @airtable_sync_endpoint_url_error = value
    end
  end

  validate :airtable_sync_endpoint_url_parses

  # Attend's table lives in one base; a new base means a new table.
  before_save :forget_airtable_table, if: -> { airtable_connection.present? && airtable_base_id_changed? }

  def airtable_base_id=(value)
    super(value.is_a?(String) ? value.strip.presence : value)
  end

  SLACK_CHANNEL_ID_FORMAT = /\A[CG][A-Z0-9]+\z/

  validate :slack_channel_can_hold_participants, if: :will_save_change_to_slack_channel_id?

  def slack_channel_id=(value)
    super(value.is_a?(String) ? value.strip.upcase.presence : value)
  end

  # The channel participants may be invited to, or nil. Everything that sends
  # an invite asks here rather than reading slack_channel_id: a channel saved
  # earlier can since have become one of Attend's own.
  def slack_channel_for_invites
    slack_channel_id.presence unless internal_slack_channel?
  end

  has_one_attached :logo
  has_one_attached :banner

  # Whether Attend issues this event's visa letters itself: not at all, only
  # to people staff invite to apply, or to anyone through the public form.
  VISA_LETTER_MODES = %w[off invite_only open].freeze

  ALLOWED_LOGO_CONTENT_TYPES = %w[image/jpeg image/png image/gif image/webp image/svg+xml].freeze
  MAX_LOGO_BYTE_SIZE = 5.megabytes

  # Google Wallet hero images only support PNG and JPEG
  ALLOWED_BANNER_CONTENT_TYPES = %w[image/jpeg image/png].freeze
  MAX_BANNER_BYTE_SIZE = 5.megabytes

  validate :acceptable_logo
  validate :acceptable_banner
  validate :hotel_scan_context_belongs_to_event, if: :will_save_change_to_hotel_scan_context_id?
  validates :visa_letters, inclusion: { in: VISA_LETTER_MODES }, allow_blank: true
  validate :visa_letter_deadline_is_a_date

  belongs_to :event_series, optional: true

  has_many :participant_events, dependent: :destroy
  has_many :participants, through: :participant_events
  has_many :event_role_assignments, dependent: :destroy
  has_many :staff_users, through: :event_role_assignments, source: :user
  has_many :event_volunteers, dependent: :destroy
  has_many :incidents, dependent: :destroy
  has_many :notes, dependent: :destroy
  has_many :audit_logs, dependent: :delete_all
  has_many :invitations, dependent: :destroy
  # Issued letters are what embassies verify against, so an event that has
  # any can't be deleted out from under them.
  has_many :visa_letter_applications, dependent: :restrict_with_error
  has_many :visa_letter_invitations, dependent: :destroy
  has_many :visa_letter_templates, dependent: :destroy
  has_many :event_api_tokens, dependent: :destroy
  has_many :webhook_endpoints, dependent: :destroy

  # The event's own registration site, for events that run one with Attend
  # behind it (see docs/whitelabel). An origin is a scheme and host with no
  # path: browsers on these may call the Registration API, and the hosted
  # signing page only sends people back to one of them.
  MAX_REGISTRATION_SITE_ORIGINS = 10
  normalizes :registration_site_origins, with: ->(origins) {
    Array(origins).filter_map { |origin| Event.normalize_origin(origin) || origin.to_s.strip.presence }.uniq
  }
  validate :registration_site_origins_are_origins, if: :will_save_change_to_registration_site_origins?

  # "https://Example.com/path" => "https://example.com". nil when it isn't
  # an http(s) URL. Plain http is for a site running on localhost.
  def self.normalize_origin(value)
    uri = URI.parse(value.to_s.strip)
    return nil unless uri.is_a?(URI::HTTP) && uri.host.present? && uri.userinfo.nil?
    return nil if uri.scheme == "http" && !%w[localhost 127.0.0.1].include?(uri.host)

    default_port = uri.port == uri.default_port
    "#{uri.scheme}://#{uri.host.downcase}#{":#{uri.port}" unless default_port}"
  rescue URI::InvalidURIError
    nil
  end

  def registration_site_origin?(origin)
    normalized = self.class.normalize_origin(origin)
    normalized.present? && registration_site_origins.include?(normalized)
  end

  # Whether a URL is on the event's own site, so it's safe to redirect to.
  def registration_site_url?(url)
    registration_site_origin?(url)
  end
  has_many :slack_blasts, dependent: :destroy
  has_many :messages, dependent: :destroy
  has_many :scan_contexts, dependent: :destroy
  has_many :readers, dependent: :destroy
  has_many :rooming_contexts, dependent: :destroy
  has_many :rooming_plans
  has_many :rooms
  has_many :groups, dependent: :destroy
  has_many :export_templates, dependent: :destroy
  has_many :custom_documents, dependent: :destroy
  has_many :event_resources, dependent: :destroy
  has_many :import_batches, dependent: :delete_all
  has_many :email_logs, dependent: :nullify
  has_many :incident_reports, dependent: :nullify
  has_many :tickets, dependent: :nullify
  has_one :airtable_connection, dependent: :destroy
  belongs_to :hotel_scan_context, class_name: "ScanContext", optional: true
  belongs_to :airtable_config_updated_by, class_name: "User", optional: true

  # events.hotel_scan_context_id references scan_contexts, which are destroyed
  # before the event row is deleted — clear it first or the FK rejects the delete
  before_destroy prepend: true do
    update_column(:hotel_scan_context_id, nil) if hotel_scan_context_id?
  end

  after_create :create_default_scan_context

  RESERVED_SLUGS = %w[
    new events users settings search audit_logs blazer console jobs
    api admin dashboard login logout sign_in sign_out series
  ].freeze

  validates :name, presence: true

  # Blank linking modes mean "same as the series".
  validates :github_linking, :itch_linking, inclusion: { in: EventSeries::ACCOUNT_LINKING_MODES }, allow_blank: true
  validates :github_help_url, :itch_help_url, format: { with: %r{\Ahttps://\S+\z}, message: "must start with https://" }, allow_blank: true

  # Support email is the from/reply-to on every participant- and guardian-facing
  # email, so it has to be an address we actually control. Required from setup
  # onwards; older events created before this rule keep passing validation until
  # someone edits the field (hence allow_blank on the format check).
  #
  # Which domains count is configuration, not code: config/support_email.yml,
  # or SUPPORT_EMAIL_DOMAINS (comma-separated) to replace the list outright.
  #
  # An override that names no domain (" ", ",") is ignored rather than
  # trusted: an empty list would turn the format check below into one that
  # accepts "team@" and rejects every real address. With no domain from
  # either place there is nothing sensible to validate against, so say so.
  def self.support_email_domains(override: ENV["SUPPORT_EMAIL_DOMAINS"], configured: Rails.application.config_for(:support_email)[:domains])
    clean = ->(domains) { Array(domains).map { |domain| domain.to_s.strip.downcase }.compact_blank.uniq }
    domains = clean.call(override.to_s.split(",")).presence || clean.call(configured)
    if domains.empty?
      raise ArgumentError, "No support email domains configured: list at least one under `domains` in config/support_email.yml"
    end

    domains.freeze
  end

  SUPPORT_EMAIL_DOMAINS = support_email_domains
  SUPPORT_EMAIL_DOMAINS_SENTENCE = SUPPORT_EMAIL_DOMAINS.map { |d| "@#{d}" }
    .to_sentence(two_words_connector: " or ", last_word_connector: ", or ").freeze
  SUPPORT_EMAIL_FORMAT = /\A[^@\s]+@(?:#{SUPPORT_EMAIL_DOMAINS.map { |d| Regexp.escape(d) }.join("|")})\z/i

  normalizes :support_email, with: ->(v) { v.strip.downcase.presence }

  validates :support_email, presence: true, on: :create, unless: :imported?
  validates :support_email, presence: true, on: :update, if: :support_email_changed?
  validates :support_email,
            format: {
              with: SUPPORT_EMAIL_FORMAT,
              message: "must be a #{SUPPORT_EMAIL_DOMAINS_SENTENCE} address"
            },
            allow_blank: true

  validates :slug, presence: true,
                   uniqueness: true,
                   format: { with: /\A[a-z0-9-]+\z/, message: "must be lowercase with no spaces (dashes allowed)" },
                   exclusion: { in: RESERVED_SLUGS, message: "is reserved and cannot be used" }

  before_validation :generate_slug_from_name, if: -> { slug.blank? && name.present? }
  before_validation :assign_default_docuseal_host, on: :create, if: -> { docuseal_host.blank? }

  # Typed on the event's own clock; a timezone submitted in the same form
  # applies (see EventLocalTimes).
  event_local_times :starts_at, :ends_at, :registration_open_at, :registration_close_at,
                    :arrival_opens_at, :arrival_closes_at

  before_update :flag_waiver_dates_stale, if: :local_event_dates_changed?
  before_save :clear_stale_place_ids, if: :venue_identity_changing?
  after_save :geocode_location, if: :should_geocode?
  after_save :queue_place_id_resolution, if: :should_resolve_place_ids?
  after_save :send_pending_guardian_invites, if: :guardian_invites_just_unlocked?
  # Queued before the resync, so it is what tells the people it reopens.
  after_update_commit :restore_minor_safeguards, if: :start_date_just_moved_earlier?
  after_update_commit :resync_registrations, if: :registration_requirements_just_changed?
  after_save :send_held_onboarding_invites, if: :onboarding_invites_just_released?
  after_save :mark_hotel_scan_context_as_lodging, if: :saved_change_to_hotel_scan_context_id?

  attr_accessor :api_key

  def generate_api_key!
    key = "attn_#{SecureRandom.hex(32)}"
    update!(api_key_digest: Digest::SHA256.hexdigest(key))
    @api_key = key
    key
  end

  # Revokes the API keys `user` issued for this event unless they still run it
  # (another role, their series, or global admin). See EventRoleAssignment#remove!.
  # Returns the keys it revoked.
  def revoke_api_tokens_issued_by_former_admin!(user)
    return [] if user.event_admin_for?(self)

    event_api_tokens.active.where(user: user).to_a.each(&:revoke!)
  end

  def self.find_by_api_key(key)
    return nil if key.blank?

    digest = Digest::SHA256.hexdigest(key)
    find_by(api_key_digest: digest)
  end

  def api_key_set?
    api_key_digest.present?
  end

  def vote_event_linked?
    vote_event_id.present?
  end

  # Persists the linkage to a vote.hackclub.com event from an API response body.
  def link_vote_event!(body)
    update!(
      vote_event_id: body["id"],
      vote_event_slug: body["slug"],
      vote_event_admin_url: body["adminUrl"],
      vote_event_gallery_url: body["galleryUrl"],
      vote_event_linked_at: Time.current.iso8601
    )
  end

  def to_param
    slug
  end

  scope :drafts, -> { where(setup_completed_at: nil) }
  # Events brought in by an import to hold another app's records (Envoy's
  # past events, for their visa letters), rather than ones Attend ran.
  scope :not_imported, -> { where("events.config->>'imported_from' IS NULL") }
  # Events whose staff may still work the shared support queue, for senders we
  # can't place at any event: anytime before the event through 7 days after it
  # ends.
  scope :within_support_window, -> { where(ends_at: 7.days.ago..) }
  # People others added to work this event who haven't confirmed any of their
  # places here (see AwaitsAcceptance).
  def unconfirmed_worker_ids
    @unconfirmed_worker_ids ||= workers_by_confirmation.last - workers_by_confirmation.first
  end

  # Whether +viewer+ may see nothing of someone working this event but their
  # email. +viewer+ is nil for an API key. Scans and incidents keep naming people
  # who no longer have a place here, and nothing says whether they ever confirmed
  # one, so they count as unconfirmed too.
  def worker_hidden_from?(user, viewer)
    return false if viewer&.global_admin? || viewer == user
    return true if unconfirmed_worker_ids.include?(user.id)

    !user.global_admin? && workers_by_confirmation.first.exclude?(user.id)
  end

  # The user IDs with a confirmed place here, and those with one waiting.
  def workers_by_confirmation
    @workers_by_confirmation ||= begin
      places = [ event_role_assignments, event_volunteers ]
      places << SeriesRoleAssignment.where(event_series_id: event_series_id) if event_series_id
      rows = places.flat_map { |scope| scope.pluck(:user_id, :pending_acceptance) }
      rows.partition { |_user_id, pending| !pending }.map { |group| group.to_set(&:first) }
    end
  end
  private :workers_by_confirmation

  def registration_site_origins_are_origins
    if registration_site_origins.size > MAX_REGISTRATION_SITE_ORIGINS
      errors.add(:registration_site_origins, "can list at most #{MAX_REGISTRATION_SITE_ORIGINS} sites")
    end

    bad = registration_site_origins.reject { |origin| self.class.normalize_origin(origin) == origin }
    return if bad.empty?

    errors.add(:registration_site_origins,
      "must be https:// addresses with no path (#{bad.to_sentence} #{bad.one? ? "isn't" : "aren't"})")
  end
  private :registration_site_origins_are_origins

  scope :not_ended, -> { where(ends_at: nil).or(where(ends_at: Time.current..)) }

  # The events that put `user` in the admin help Slack channel: an
  # ADMIN_HELP_CHANNEL_ROLES role on the event itself, or any role on its
  # series, for events that haven't ended. Undated drafts count, since setting
  # an event up is when people most need help. A global admin's blanket access
  # doesn't count here, or every event would be listed.
  #
  # `user` is a User, a user id, or the users.id Arel column:
  # User.admin_help_channel_members passes the column to correlate this into an
  # EXISTS, so the channel and the support lookup share one rule.
  scope :admin_help_events_for, ->(user) {
    user = user.id if user.is_a?(User)
    via_event = EventRoleAssignment.where(role: User::ADMIN_HELP_CHANNEL_ROLES)
      .where(EventRoleAssignment.arel_table[:user_id].eq(user)).select(:event_id)
    via_series = SeriesRoleAssignment.where(SeriesRoleAssignment.arel_table[:user_id].eq(user)).select(:event_series_id)

    not_ended.where(id: via_event).or(not_ended.where(event_series_id: via_series))
  }

  # The events that put `user` in the org support Slack channel: any role on
  # the event or its series, from before the event until ORG_SUPPORT_GRACE
  # after it ends. Undated drafts count. Takes the same `user` forms as
  # admin_help_events_for.
  ORG_SUPPORT_GRACE = 7.days

  scope :org_support_events_for, ->(user) {
    user = user.id if user.is_a?(User)
    via_event = EventRoleAssignment.where(EventRoleAssignment.arel_table[:user_id].eq(user)).select(:event_id)
    via_series = SeriesRoleAssignment.where(SeriesRoleAssignment.arel_table[:user_id].eq(user)).select(:event_series_id)
    window = where(ends_at: nil).or(where(ends_at: ORG_SUPPORT_GRACE.ago..))

    window.where(id: via_event).or(window.where(event_series_id: via_series))
  }

  def setup_complete?
    setup_completed_at.present?
  end

  def active?
    return false if starts_at.nil? || ends_at.nil?

    Time.current.between?(starts_at, ends_at)
  end

  def completed?
    ends_at.present? && local_end_date < local_today
  end

  def registration_open?
    return false if registration_open_at.nil? || registration_close_at.nil?

    Time.current.between?(registration_open_at, registration_close_at)
  end

  def event_time_zone
    ActiveSupport::TimeZone[timezone.to_s.presence || "UTC"] || Time.zone
  end

  # The dashboard uses the event's local clock for phase labels. A multi-day
  # event remains live until its configured end timestamp, even when its start
  # date is yesterday.
  def phase_at(time = Time.current)
    local_time = time.in_time_zone(event_time_zone)
    return :upcoming if starts_at.blank? || local_time < starts_at.in_time_zone(event_time_zone)
    return :ended if ends_at.present? && local_time >= ends_at.in_time_zone(event_time_zone)

    :live
  end

  # IANA identifier (e.g. "America/Los_Angeles") for API clients — `timezone`
  # holds a Rails zone name like "Pacific Time (US & Canada)", which JS's
  # Intl APIs don't understand.
  def timezone_identifier
    ActiveSupport::TimeZone[timezone.to_s]&.tzinfo&.name
  end

  def effective_timezone_identifier
    event_time_zone.tzinfo.name
  end

  def event_local_time_zone
    event_time_zone
  end

  # Neither end of the arrival window is set, so attendees' dashboards fall
  # back to "contact the team" copy. Staff get nagged about it on every admin
  # page for the event until it's filled in or the event is over.
  def arrival_window_missing?
    arrival_opens_at.nil? && arrival_closes_at.nil? && !completed?
  end

  # One-line "when to arrive" summary for the participant dashboard, in the
  # event's timezone. Nil when neither end of the arrival window is published,
  # so callers can fall back to "contact the team" copy.
  def formatted_arrival_window
    tz = event_time_zone
    opens = arrival_opens_at&.in_time_zone(tz)
    closes = arrival_closes_at&.in_time_zone(tz)
    return nil if opens.nil? && closes.nil?

    if opens && closes
      if opens.to_date == closes.to_date
        "Arrive between #{opens.strftime('%-I:%M %p')} and #{closes.strftime('%-I:%M %p %Z')} on #{opens.strftime('%A, %B %-d')}."
      else
        "Arrive between #{opens.strftime('%A, %B %-d at %-I:%M %p')} and #{closes.strftime('%A, %B %-d at %-I:%M %p %Z')}."
      end
    elsif opens
      "Arrive from #{opens.strftime('%A, %B %-d at %-I:%M %p %Z')}."
    else
      "Arrive by #{closes.strftime('%A, %B %-d at %-I:%M %p %Z')}."
    end
  end

  # Start and end on the event's own clock. Times are stored in UTC, so an
  # evening start west of UTC reads as the next day unless converted first.
  def local_starts_at
    starts_at&.in_time_zone(event_time_zone)
  end

  def local_ends_at
    ends_at&.in_time_zone(event_time_zone)
  end

  def local_start_date
    local_starts_at&.to_date
  end

  def local_end_date
    local_ends_at&.to_date
  end

  def local_today
    Time.current.in_time_zone(event_time_zone).to_date
  end

  def formatted_date_range
    return nil if starts_at.nil? || ends_at.nil?

    start_date = local_start_date
    end_date = local_end_date

    if start_date == end_date
      start_date.strftime("%B %-d, %Y")
    elsif start_date.year == end_date.year && start_date.month == end_date.month
      "#{start_date.strftime('%B %-d')} - #{end_date.strftime('%-d, %Y')}"
    elsif start_date.year == end_date.year
      "#{start_date.strftime('%B %-d')} - #{end_date.strftime('%B %-d, %Y')}"
    else
      "#{start_date.strftime('%B %-d, %Y')} - #{end_date.strftime('%B %-d, %Y')}"
    end
  end

  # DocuSeal waiver templates have the event dates printed on them when they're
  # cloned (Docuseal::DefaultTemplateSetup), and each sent waiver snapshots its
  # template. Moving the event's dates after waivers have gone out leaves those
  # waivers showing the old dates until the Attend team fixes them by hand.
  def waiver_dates_stale?
    waiver_dates_stale_since.present?
  end

  def waivers_issued?
    Consent.joins(:participant_event)
      .where(participant_events: { event_id: id })
      .where(consent_type: %w[waiver freedom_waiver])
      .where.not(docuseal_envelope_id: nil)
      .exists?
  end

  def clear_waiver_dates_stale!
    update!(waiver_dates_stale_since: nil)
  end

  def freedom_waivers_enabled?
    ActiveModel::Type::Boolean.new.cast(freedom_waivers_enabled)
  end

  def travel_enabled?
    # Events created before this toggle existed have no config key — treat as enabled
    return true if travel_enabled.nil?

    ActiveModel::Type::Boolean.new.cast(travel_enabled)
  end

  def visa_options_enabled?
    ActiveModel::Type::Boolean.new.cast(visa_options_enabled)
  end

  def visa_letter_type_selection?
    ActiveModel::Type::Boolean.new.cast(visa_letter_type_selection)
  end

  def visa_letters_mode
    VISA_LETTER_MODES.include?(visa_letters) ? visa_letters : "off"
  end

  def imported?
    config.to_h["imported_from"].present?
  end

  def visa_letters_enabled?
    visa_letters_mode != "off"
  end

  # The public form takes applications until the deadline, a date on the
  # event's own clock. Invited applicants aren't held to either.
  def accepting_visa_letter_applications?
    return false unless visa_letters_mode == "open"

    deadline = visa_letter_closes_on
    deadline.nil? || local_today <= deadline
  end

  # Events whose public form is taking visa letter applications today,
  # soonest first. Only announced, dated events: the list is public, and a
  # draft's venue isn't (see LandingStats). The deadline is a date on each
  # event's own clock, so it's checked per event rather than in SQL. The home
  # page and dashboard show this on every load, so the ids are cached briefly;
  # the form itself checks the event live.
  def self.open_for_visa_letters
    ids = Rails.cache.fetch("events/open_for_visa_letters", expires_in: 5.minutes) do
      where("config->>'visa_letters' = 'open'").where.not(setup_completed_at: nil)
        .where(ends_at: Time.current..).select(&:accepting_visa_letter_applications?).map(&:id)
    end
    where(id: ids).order(:starts_at).to_a
  end

  # The deadline staff set, if they set one.
  def visa_letter_deadline_date
    Date.iso8601(visa_letter_deadline.to_s) if visa_letter_deadline.present?
  rescue Date::Error
    nil
  end

  # The last day the public form takes applications: the deadline staff set,
  # otherwise a week before the event starts, so it moves with the event.
  def visa_letter_closes_on
    visa_letter_deadline_date || visa_letter_default_deadline
  end

  def visa_letter_default_deadline
    local_start_date&.-(7)
  end

  def visa_letter_rejection_reasons_list
    Array(visa_letter_rejection_reasons).map(&:to_s).compact_blank
  end

  # Finds or creates the stay during the event. Nothing in the app creates a
  # stay implicitly (organizers add them, and an event may have none), so
  # this is for callers that explicitly want that stay. Two requests racing
  # to create it both land on the one row the partial unique index allows.
  def main_rooming_context
    rooming_contexts.find_by(kind: :main) ||
      rooming_contexts.create!(kind: :main, name: RoomingContext::MAIN_NAME, enrollment: :everyone)
  rescue ActiveRecord::RecordNotUnique
    rooming_contexts.find_by!(kind: :main)
  end

  def accommodation_enabled?
    ActiveModel::Type::Boolean.new.cast(accommodation_enabled)
  end

  def guardian_invites_locked?
    ActiveModel::Type::Boolean.new.cast(guardian_invites_locked)
  end

  # While held, adding a participant (admin form, API, CSV import) records
  # their onboarding invitation without emailing it, so organizers can build
  # the list and remove people before anyone hears about the event. Series HQ
  # releases them all at once.
  def onboarding_invites_held?
    ActiveModel::Type::Boolean.new.cast(onboarding_invites_held)
  end

  # While paused, mail for this event is dropped rather than queued: nothing
  # goes out later when it's unpaused, so anything that mattered has to be
  # resent by hand.
  def emails_paused?
    ActiveModel::Type::Boolean.new.cast(emails_paused) || event_series&.emails_paused? || false
  end

  # Required unless a global admin has turned it off, so an event that never
  # touched the setting requires it.
  def identity_verification_required?
    return true if identity_verification_required.nil?

    ActiveModel::Type::Boolean.new.cast(identity_verification_required)
  end

  def held_invitations_count
    invitations.held.count
  end

  # Emails every invitation recorded while onboarding invitations were held,
  # and stops holding new ones. Also the way to send invitations a CSV import
  # added silently on an event that never held — the job just finds fewer.
  def release_onboarding_invites!
    if onboarding_invites_held?
      update!(onboarding_invites_held: false) # after_save enqueues the job
    else
      SendHeldOnboardingInvitesJob.perform_later(id)
    end
  end

  def roommate_preferences_enabled?
    ActiveModel::Type::Boolean.new.cast(roommate_preferences_enabled)
  end

  def nfc_badges_enabled?
    ActiveModel::Type::Boolean.new.cast(nfc_badges_enabled)
  end

  def nfc_badge_write_on_checkin_enabled?
    ActiveModel::Type::Boolean.new.cast(nfc_badge_write_on_checkin_enabled)
  end

  def groups_enabled?
    ActiveModel::Type::Boolean.new.cast(groups_enabled)
  end

  # A connected event only needs a base: Attend creates its own table there
  # (Airtable::RecordsSync). A pasted token drives the Sync API, which needs
  # the synced table and its sync source too.
  def airtable_sync_configured?
    return airtable_base_id.present? if airtable_connection.present?

    airtable_api_key.present? &&
      airtable_base_id.present? &&
      airtable_sync_source_id.present? &&
      airtable_sync_table_id.present?
  end

  # Whether the event has an Airtable account of its own to sync with.
  def airtable_credentials?
    airtable_connection.present? || airtable_api_key.present?
  end

  def airtable_sync_via_records?
    airtable_connection.present?
  end

  # The SQL counterpart of #airtable_sync_configured?, for the scheduled sync.
  #
  # Written as raw SQL on purpose. `where.not(airtable_sync_source_id: [nil, ""])`
  # looks equivalent but isn't: `normalizes` above rewrites query values too, so
  # the "" collapses to nil and the predicate degrades to `IS NOT NULL` — which
  # matches every event that has an empty string stored (any event whose
  # integrations form was ever saved blank). Those events then reach
  # Airtable::Client, which raises on the blank key, once per event per run.
  scope :with_airtable_sync_configured, -> {
    where("NULLIF(BTRIM(events.config ->> 'airtable_base_id'), '') IS NOT NULL")
      .where(<<~SQL.squish)
        EXISTS (SELECT 1 FROM airtable_connections WHERE airtable_connections.event_id = events.id)
        OR (
          events.airtable_api_key IS NOT NULL
          AND NULLIF(BTRIM(events.airtable_sync_source_id), '') IS NOT NULL
          AND NULLIF(BTRIM(events.airtable_sync_table_id), '') IS NOT NULL
        )
      SQL
  }

  scope :with_airtable_sync_active, -> {
    with_airtable_sync_configured.where(airtable_sync_paused_at: nil)
  }

  # AirtableJobs::SyncAllJob runs every 5 minutes and only advances
  # airtable_synced_at on success, so anything older than this means the sync
  # has been failing. The job rescues per event and only emails once a
  # failure has lasted, so this is the first place a failing sync shows up.
  AIRTABLE_SYNC_STALE_AFTER = 30.minutes

  def airtable_sync_stale?
    return false unless airtable_sync_configured?
    # A paused sync isn't drifting silently — it has its own explicit state, an
    # error message, and an email already sent to whoever can fix it.
    return false if airtable_sync_paused?

    airtable_synced_at.nil? || airtable_synced_at < AIRTABLE_SYNC_STALE_AFTER.ago
  end

  def airtable_sync_paused?
    airtable_sync_paused_at.present?
  end

  # A configuration error stops the schedule. Retrying broken credentials
  # every 5 minutes never fixes them; it just buries the real signal under
  # thousands of identical errors. A human re-saving the config (or hitting
  # "Sync Now") is the only thing that resumes it.
  def pause_airtable_sync!(error_message)
    update_columns(
      airtable_sync_paused_at: Time.current,
      airtable_sync_error: error_message,
      airtable_sync_error_at: Time.current
    )
  end

  # Rate limits, 5xx and timeouts clear up on their own, so the schedule keeps
  # going and only the streak is recorded. One UPDATE adds to the count in SQL,
  # so a manual "Sync Now" overlapping the scheduled run can't lose a failure.
  def record_airtable_sync_failure!(error_message)
    now = Time.current
    scope = self.class.where(id: id)
    scope.update_all([
      "airtable_sync_failures = airtable_sync_failures + 1, " \
      "airtable_sync_failing_since = COALESCE(airtable_sync_failing_since, ?), " \
      "airtable_sync_error = ?, airtable_sync_error_at = ?",
      now, error_message, now
    ])

    # Only the count is read back, not the whole row. It's nil when the event
    # was deleted mid-run, and then there's nothing left to record.
    failures = scope.pick(:airtable_sync_failures)
    return if failures.nil?

    self.airtable_sync_failures = failures
    clear_attribute_changes([ :airtable_sync_failures ])
  end

  # Report a failing sync once per streak: after enough runs in a row fail, or
  # once it has been failing for long enough (runs can be further apart than
  # 5 minutes when Airtable keeps the job waiting), whichever comes first.
  AIRTABLE_SYNC_ALERT_AFTER_FAILURES = 12
  AIRTABLE_SYNC_ALERT_AFTER_FAILING_FOR = 3.hours

  # True only for the run that records the alert, and only once the streak is
  # due one, so two overlapping runs can't both send it.
  def claim_airtable_sync_alert!
    self.class
      .where(id: id, airtable_sync_alerted_at: nil)
      .where(
        "airtable_sync_failures >= ? OR airtable_sync_failing_since < ?",
        AIRTABLE_SYNC_ALERT_AFTER_FAILURES, AIRTABLE_SYNC_ALERT_AFTER_FAILING_FOR.ago
      )
      .update_all(airtable_sync_alerted_at: Time.current) == 1
  end

  AIRTABLE_SYNC_STREAK_RESET = {
    airtable_sync_error: nil,
    airtable_sync_error_at: nil,
    airtable_sync_failures: 0,
    airtable_sync_failing_since: nil,
    airtable_sync_alerted_at: nil
  }.freeze

  def record_airtable_sync_success!
    update_columns(airtable_synced_at: Time.current, **AIRTABLE_SYNC_STREAK_RESET)
  end

  def resume_airtable_sync!
    update_columns(airtable_sync_paused_at: nil, **AIRTABLE_SYNC_STREAK_RESET)
  end

  # Whoever last saved the Airtable credentials — the only person who can
  # actually fix them, so the one we email when the sync pauses. Events
  # configured before airtable_config_updated_by_id existed still have an audit
  # trail (the integrations form writes an `update_integrations` log), so fall
  # back to that rather than leaving them with nobody to notify.
  def airtable_config_last_saved_by
    airtable_config_updated_by || last_integrations_saver
  end

  # Whose Airtable account the sync writes to: whoever connected it, or
  # whoever pasted the token. Tokens saved before airtable_token_saved_by_id
  # existed count as the last saver's. Nil when that person's account is gone.
  def airtable_sync_owner
    return airtable_connection.connected_by if airtable_connection.present?
    return User.find_by(id: airtable_token_saved_by_id) if airtable_token_saved_by_id.present?

    airtable_config_last_saved_by
  end

  # The sync carries every participant's details into its owner's account, so
  # it runs only while they could still set it up themselves
  # (EventPolicy#manage_integrations?).
  def airtable_sync_owner_has_access?
    airtable_sync_owner&.ops_for?(self) || false
  end

  # Whether event admins own the account the sync writes to and chose where in
  # it the rows go. Ops may run the sync, but not take out through it what
  # they can't export (Airtable::SyncService::EVENT_ADMIN_COLUMNS).
  def airtable_sync_set_up_by_event_admin?
    [ airtable_sync_owner, airtable_config_last_saved_by ].all? { |user| user&.event_admin_for?(self) }
  end

  # Changing the base or endpoint doesn't make the saved token someone else's:
  # only pasting one does.
  def record_airtable_config_saver!(user, token_pasted:)
    token_owner_id = token_pasted ? user.id : airtable_token_saved_by_id.presence || airtable_config_last_saved_by&.id
    update_columns(
      airtable_config_updated_by_id: user.id,
      config: airtable_api_key.present? ? config.merge("airtable_token_saved_by_id" => token_owner_id) : config
    )
  end

  def venue_coordinates
    return nil if location_latitude.blank? || location_longitude.blank?
    { lat: location_latitude.to_f, lon: location_longitude.to_f }
  end

  # Place ids are only looked up by venue name near the coordinates, so
  # there's nothing to search for without both.
  def venue_lookup_possible?
    venue_name.present? && location_latitude.present? && location_longitude.present?
  end

  def logo_displayable?
    return true if logo.attached? && logo.content_type == "image/svg+xml"

    displayable_image?(logo)
  end

  # Memoized because list views reach this once or twice per row via
  # ParticipantEvent#applicable_custom_documents, and all rows share this
  # instance when :event is preloaded.
  def active_custom_documents
    @active_custom_documents ||= if custom_documents.loaded?
      custom_documents.select { |doc| doc.archived_at.nil? }.sort_by(&:created_at)
    else
      custom_documents.active.order(:created_at).to_a
    end
  end

  # Branding fallback: an event without its own logo/banner inherits its
  # series' assets. Used in the admin UI and wallet pass generation (banner).
  def effective_logo
    return logo if logo.attached?

    series_logo = event_series&.logo
    series_logo if series_logo&.attached?
  end

  def effective_banner
    return banner if banner.attached?

    series_banner = event_series&.banner
    series_banner if series_banner&.attached?
  end

  # Onboarding branding and registration notes come from the series, so
  # every event in it looks and reads the same.
  def brand_theme
    theme = event_series&.brand_theme
    theme if theme&.active?
  end

  def registration_note
    event_series&.registration_note.presence
  end

  def address_note
    event_series&.address_note.presence
  end

  def tshirt_note
    event_series&.tshirt_note.presence
  end

  def hide_privacy_notes?
    event_series&.hide_privacy_notes? || false
  end

  # Hidden when the event hides it or its series does.
  def hide_invitation_letter?
    ActiveModel::Type::Boolean.new.cast(hide_invitation_letter) || event_series&.hide_invitation_letter? || false
  end

  # Account linking is set on the event, falling back to its series; an
  # event outside a series can still ask for accounts.
  def account_linking_mode(provider)
    own = config&.[]("#{provider}_linking")
    return own if EventSeries::ACCOUNT_LINKING_MODES.include?(own)

    event_series&.account_linking_mode(provider) || "off"
  end

  def account_help_url(provider)
    config&.[]("#{provider}_help_url").presence || event_series&.account_help_url(provider)
  end

  def linked_account_providers
    EventSeries::ACCOUNT_LINKING_PROVIDERS.reject { |provider| account_linking_mode(provider) == "off" }
  end

  def required_account_providers
    linked_account_providers.select { |provider| account_linking_mode(provider) == "required" }
  end

  def account_linking_step?
    linked_account_providers.any?
  end

  # Outbound-mail contact: the event's own support email, else its series'
  # contact email, else the global default. Older series may hold a contact
  # email on a domain we don't control, which is never a sender.
  def effective_support_email
    series_email = event_series&.contact_email
    series_email = nil unless series_email.to_s.match?(SUPPORT_EMAIL_FORMAT)

    support_email.presence || series_email || "team@hackclub.com"
  end

  private

  def travel_calendar_event_ids
    [ id ]
  end

  def visa_letter_deadline_is_a_date
    return if visa_letter_deadline.blank? || visa_letter_deadline_date

    errors.add(:visa_letter_deadline, "must be a date")
  end

  def assign_default_docuseal_host
    self.docuseal_host = Docuseal::HostConfig.default_host
  end

  def forget_airtable_table
    self.airtable_sync_table_id = nil
  end

  def airtable_sync_endpoint_url_parses
    return if airtable_sync_endpoint_url_error.nil?

    errors.add(:airtable_sync_endpoint_url,
      "doesn't look like an Airtable sync endpoint. It should look like https://api.airtable.com/v0/appXXXX/tblXXXX/sync/XXXX")
  end

  def internal_slack_channel?
    slack_channel_id.present? && slack_channel_id.strip.upcase.in?(Setting.internal_slack_channel_ids)
  end

  def slack_channel_can_hold_participants
    return if slack_channel_id.blank?

    if !slack_channel_id.match?(SLACK_CHANNEL_ID_FORMAT)
      errors.add(:slack_channel_id, "doesn't look like a Slack channel ID, such as C0123456789")
    elsif internal_slack_channel?
      errors.add(:slack_channel_id, "is one of Attend's own channels, so participants can't be invited to it")
    end
  end

  def acceptable_logo
    return unless attachment_changes["logo"].present?

    unless ALLOWED_LOGO_CONTENT_TYPES.include?(logo.content_type)
      errors.add(:logo, "must be a JPEG, PNG, GIF, WebP, or SVG image")
    end

    if logo.byte_size && logo.byte_size > MAX_LOGO_BYTE_SIZE
      errors.add(:logo, "must be smaller than 5MB")
    end

    validate_decodable_image(:logo)
  end

  def acceptable_banner
    return unless attachment_changes["banner"].present?

    unless ALLOWED_BANNER_CONTENT_TYPES.include?(banner.content_type)
      errors.add(:banner, "must be a PNG or JPEG image")
    end

    if banner.byte_size && banner.byte_size > MAX_BANNER_BYTE_SIZE
      errors.add(:banner, "must be smaller than 5MB")
    end

    validate_decodable_image(:banner)
  end

  def participant_events_to_update
    participant_events.to_a
  end

  def generate_slug_from_name
    self.slug = name.downcase.gsub(/\s+/, "-").gsub(/[^a-z0-9-]/, "")
  end

  def last_integrations_saver
    audit_logs.where(action: :update_integrations)
              .where.not(actor_user_id: nil)
              .order(created_at: :desc)
              .first&.actor
  end

  def set_default_config
    self.freedom_waivers_enabled = true if freedom_waivers_enabled.nil?
    self.travel_enabled = true if travel_enabled.nil?
    self.visa_options_enabled = true if visa_options_enabled.nil?
    self.accommodation_enabled = true if accommodation_enabled.nil?
    self.roommate_preferences_enabled = true if roommate_preferences_enabled.nil?
  end

  # Compares the calendar days in the event's timezone, since that's what the
  # waivers print — moving the start time within the same day changes nothing.
  # Setting dates for the first time isn't a change.
  def local_event_dates_changed?
    return false unless will_save_change_to_starts_at? || will_save_change_to_ends_at? || will_save_change_to_timezone?
    return false if starts_at_in_database.nil? || ends_at_in_database.nil?

    old_tz = ActiveSupport::TimeZone[timezone_in_database.to_s.presence || "UTC"] || Time.zone
    old_dates = [ starts_at_in_database, ends_at_in_database ].map { |t| t.in_time_zone(old_tz).to_date }
    new_dates = [ starts_at, ends_at ].map { |t| t&.in_time_zone(event_time_zone)&.to_date }
    old_dates != new_dates
  end

  def flag_waiver_dates_stale
    return if waiver_dates_stale?
    return unless waivers_issued?

    self.waiver_dates_stale_since = Time.current
  end

  def should_geocode?
    # An import's events only hold another app's records and never go on the
    # map (LandingStats), so they aren't worth a geocoder or place lookup.
    return false if imported?
    # Coordinates saved alongside the change (the form's autocomplete pick)
    # are more precise than anything the geocoder would return.
    return false if saved_change_to_location_latitude? || saved_change_to_location_longitude?

    if location_latitude.blank?
      saved_change_to_venue_name? || saved_change_to_location_address? ||
        saved_change_to_location_city? || saved_change_to_location_country?
    else
      # Already pinned: only a new address moves it. (This used to check
      # location_address_changed?, which is always false after save, so a
      # pinned event never re-geocoded at all.)
      saved_change_to_location_address?
    end
  end

  def geocode_location
    address = geocode_address_string
    return if address.blank?

    result = GeocoderService.geocode(address)
    return unless result

    update_columns(
      location_latitude: result[:latitude],
      location_longitude: result[:longitude]
    )
  end

  def geocode_address_string
    if venue_name.present? || location_address.present?
      [ venue_name, location_address, location_city, location_country ].compact.join(", ")
    else
      [ location_city, location_country ].compact.join(", ")
    end
  end

  def venue_identity_changing?
    will_save_change_to_venue_name? || will_save_change_to_location_address?
  end

  # A renamed or moved venue is a different place; drop ids that described
  # the old one. An id arriving in the same save (the form's autocomplete
  # pick) is for the new venue and stays.
  def clear_stale_place_ids
    self.apple_place_id = nil unless will_save_change_to_apple_place_id?
    self.google_place_id = nil unless will_save_change_to_google_place_id?
  end

  def should_resolve_place_ids?
    return false if imported?
    return false unless venue_lookup_possible?
    return false if apple_place_id.present? && google_place_id.present?

    saved_change_to_venue_name? || saved_change_to_location_address? ||
      saved_change_to_location_latitude? || saved_change_to_location_longitude?
  end

  # geocode_location runs first and writes coordinates with update_columns,
  # so by the time this fires the job can read them off the fresh record.
  def queue_place_id_resolution
    ResolveVenuePlaceIdsJob.perform_later(id)
  end

  # The settings Registration::Requirements reads. Changing one changes what
  # every registration here needs, so their statuses are re-derived.
  REGISTRATION_REQUIREMENT_SETTINGS = %w[travel_enabled accommodation_enabled freedom_waivers_enabled].freeze

  def registration_requirements_just_changed?
    # The start date decides who is a minor at the event, and it is read in
    # the event's timezone, so moving the zone can move the date.
    return true if saved_change_to_starts_at? || saved_change_to_timezone?
    # Registrations at an event that has ended are frozen as they stand. An
    # end moved back into the future thaws them, with whatever changed while
    # they were frozen still to be accounted for.
    return true if saved_change_to_ends_at? && ends_at_before_last_save&.past?
    return false unless saved_change_to_config?

    old_config = config_before_last_save || {}
    REGISTRATION_REQUIREMENT_SETTINGS.any? do |setting|
      ActiveModel::Type::Boolean.new.cast(old_config[setting]) != ActiveModel::Type::Boolean.new.cast(config[setting])
    end
  end

  # The local start date before the last save, on the clock it had then.
  def local_start_date_before_last_save
    zone = ActiveSupport::TimeZone[timezone_before_last_save.to_s.presence || "UTC"] || Time.zone
    starts_at_before_last_save&.in_time_zone(zone)&.to_date
  end

  # An earlier start can make someone who counted as an adult a minor again.
  def start_date_just_moved_earlier?
    return false unless saved_change_to_starts_at? || saved_change_to_timezone?

    previous = local_start_date_before_last_save
    previous.present? && local_start_date.present? && local_start_date < previous
  end

  def restore_minor_safeguards
    RestoreMinorSafeguardsJob.perform_later(id, local_start_date_before_last_save.iso8601)
  end

  def resync_registrations
    ResyncRegistrationsJob.perform_later(id)
  end

  def guardian_invites_just_unlocked?
    return false unless saved_change_to_config?

    old_config = config_before_last_save || {}
    was_locked = ActiveModel::Type::Boolean.new.cast(old_config["guardian_invites_locked"])
    now_unlocked = !guardian_invites_locked?

    was_locked && now_unlocked
  end

  def onboarding_invites_just_released?
    return false unless saved_change_to_config?

    old_config = config_before_last_save || {}
    was_held = ActiveModel::Type::Boolean.new.cast(old_config["onboarding_invites_held"])

    was_held && !onboarding_invites_held?
  end

  def send_held_onboarding_invites
    SendHeldOnboardingInvitesJob.perform_later(id)
  end

  def send_pending_guardian_invites
    SendPendingGuardianInvitesJob.perform_later(id)
    # Custom documents added while locked deferred reopening completed
    # participants until now.
    ReopenParticipantsForCustomDocumentsJob.perform_later(id)
  end

  def create_default_scan_context
    scan_contexts.create!(
      name: "Event check-in",
      checks_in: true,
      is_travel_pickup: false,
      position: 0
    )
  end

  # Picking the hotel scan point makes its scans place people at lodging,
  # unless staff already gave it a kind that places them somewhere else.
  def mark_hotel_scan_context_as_lodging
    return unless hotel_scan_context&.event_id == id

    hotel_scan_context.update!(kind: "lodging") if hotel_scan_context.tracking_only?
  end

  # The hotel scan point is one of this event's own points; otherwise saving
  # it would reach into another event's scan points.
  def hotel_scan_context_belongs_to_event
    return if hotel_scan_context.nil? || hotel_scan_context.event_id == id

    errors.add(:hotel_scan_context, "must be one of this event's scan points")
  end
end
