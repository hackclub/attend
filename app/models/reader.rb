# A check-in reader: an unattended device with a screen, an NFC reader and a
# QR scanner, standing at one scan point of one event. It pairs itself
# (ReaderPairing), then holds its own token and takes its event, scan point
# and settings from this record, so staff manage it from Attend.
#
# The token is not a person. It reaches the reader's heartbeat, its event's
# check-in keys and recording a scan for its event, and nothing else
# (Api::V1::BaseController#authenticate_reader!). A reader stands in public
# and its storage can be pulled out, so the token is assumed to leak one day.
#
# Scans still need a person to answer for them: a reader's scans are recorded
# under its operator, the staff member who paired it (or last took it over),
# and it stops scanning the moment that person can no longer change the event.
class Reader < ApplicationRecord
  self.implicit_order_column = "created_at"

  # Tells a reader token from every other kind before any lookup, and helps
  # secret scanners recognize a leaked one.
  TOKEN_PREFIX = "attn_rdr_".freeze

  # How often a paired reader sends its heartbeat, in seconds.
  HEARTBEAT_INTERVAL = 15
  # A reader that has missed a few heartbeats is shown as offline.
  ONLINE_WITHIN = 1.minute

  NFC_STATES = %w[starting ready offline].freeze
  OFFLINE_MODES = %w[queue reject].freeze

  # Every setting is optional: a key staff haven't set is left out, and the
  # device keeps its own default for it.
  SETTING_KEYS = %w[brightness beep offline show_group show_freedom_waiver result_seconds].freeze
  BRIGHTNESS_RANGE = (0..10_000)
  RESULT_SECONDS_RANGE = (0.5..30.0)

  # What the device says about itself is stored as it came, but not at any length.
  REPORTED_STRING_LIMIT = 64

  belongs_to :event
  belongs_to :scan_context, optional: true
  belongs_to :paired_by, class_name: "User", optional: true
  belongs_to :operator, class_name: "User", optional: true
  belongs_to :revoked_by, class_name: "User", optional: true
  has_many :scans, dependent: :nullify
  has_many :pairings, class_name: "ReaderPairing", dependent: :destroy

  normalizes :name, with: ->(name) { name.squish }

  validates :name, presence: true, length: { maximum: 60 }
  validates :paired_at, presence: true
  validates :token_digest, uniqueness: true, allow_nil: true
  validate :scan_context_belongs_to_event
  validate :settings_are_valid

  scope :active, -> { where(revoked_at: nil) }
  scope :by_name, -> { order(:name, :created_at) }

  # The raw token, readable once: right after issue_token!.
  attr_accessor :token

  def self.find_by_token(token)
    return nil if token.blank?

    active.find_by(token_digest: Digest::SHA256.hexdigest(token))
  end

  # Showing who holds a freedom waiver puts safeguarding information on a
  # public screen, so only someone who can see it on their own scanner
  # (safeguarding leads and global admins) may switch it on.
  def self.may_show_freedom_waiver?(user, event)
    return false unless user && event

    info = SafeguardingInfo.new(participant_event: ParticipantEvent.new(event: event))
    SafeguardingInfoPolicy.new(user, info).show_full_details?
  end

  # Events a person may pair a reader to or move one into: the ones they can
  # change (User#can_change_event?), as one query.
  def self.manageable_events_for(user)
    return Event.none unless user
    return Event.all if user.global_admin?

    by_role = user.event_role_assignments.where.not(role: :read_only).select(:event_id)
    by_series = user.series_role_assignments.select(:event_series_id)
    Event.where(id: by_role).or(Event.where(event_series_id: by_series))
  end

  # Events whose readers a person may list: the ones they can open
  # (User#can_access_event?), read-only staff included, as one query.
  def self.visible_events_for(user)
    return Event.none unless user
    return Event.all if user.global_admin? || user.global_read_only?

    by_role = user.event_role_assignments.select(:event_id)
    by_series = user.series_role_assignments.select(:event_series_id)
    Event.where(id: by_role).or(Event.where(event_series_id: by_series))
  end

  # Replaces the token, so whatever held the old one is cut off.
  def issue_token!
    raw = "#{TOKEN_PREFIX}#{SecureRandom.urlsafe_base64(32)}"
    update!(token_digest: Digest::SHA256.hexdigest(raw))
    self.token = raw
    raw
  end

  # Unpairing. The token stops working with the next request.
  def revoke!(by: nil)
    update!(revoked_at: Time.current, revoked_by: by) unless revoked?
  end

  def revoked?
    revoked_at.present?
  end

  def active?
    !revoked?
  end

  # Why the reader may not scan right now, or nil when it may. Its scans go
  # under its operator's name, so it works only while that person could have
  # made them. The reader shows this on its screen, so it names nobody.
  def suspension_reason
    if operator.nil?
      "The staff member responsible for this reader no longer has an Attend account. Another one needs to take it over in Attend."
    elsif !operator.can_change_event?(event)
      "The staff member responsible for this reader no longer has access to #{event.name}. Another one needs to take it over in Attend."
    end
  end

  def suspended?
    suspension_reason.present?
  end

  def online?
    last_seen_at.present? && last_seen_at > ONLINE_WITHIN.ago
  end

  # Scans the reader said it was still holding when it last reported.
  def queued_scans?
    queued_scans.to_i.positive?
  end

  # What the reader said about itself in a heartbeat. Skips validations and
  # updated_at: this is bookkeeping, several times a minute.
  def record_heartbeat!(firmware_version: nil, queued_scans: nil, nfc: nil, uptime_seconds: nil)
    update_columns(
      last_seen_at: Time.current,
      firmware_version: self.class.reported_string(firmware_version) || self.firmware_version,
      queued_scans: self.class.reported_count(queued_scans),
      nfc_state: NFC_STATES.include?(nfc.to_s) ? nfc.to_s : nil,
      uptime_seconds: self.class.reported_count(uptime_seconds)
    )
  end

  def self.reported_string(value)
    value.to_s.strip.first(REPORTED_STRING_LIMIT).presence
  end

  def self.reported_count(value)
    count = Integer(value.to_s, exception: false)
    count if count && count >= 0 && count < 2**31
  end

  # Whether a scan's answer to this reader carries the person's groups.
  def shows_groups?
    settings.fetch("show_group", true) && event.groups_enabled?
  end

  # Whether a scan's answer to this reader says if the person holds a freedom
  # waiver. Off until someone allowed to switches it on.
  def shows_freedom_waiver?
    settings["show_freedom_waiver"] == true && event.freedom_waivers_enabled?
  end

  # The settings the device is sent: what staff set, with the two that decide
  # what Attend returns stated outright.
  def device_settings
    settings.slice(*SETTING_KEYS).merge(
      "show_group" => shows_groups?,
      "show_freedom_waiver" => shows_freedom_waiver?
    )
  end

  # Applies what a staff member changed. `changes` may hold :name,
  # :scan_context_id, :settings (merged into what is set; a nil value clears a
  # key), :event (a move) and :take_over. Whether `user` may change the events
  # involved is the caller's to check; what they may switch on is checked here.
  def update_by(user, changes)
    changes = changes.to_h.symbolize_keys
    freedom_waiver_was_shown = settings["show_freedom_waiver"] == true

    transaction do
      moved = changes[:event].present? && changes[:event] != event
      move_to(changes[:event], by: user) if moved
      self.name = changes[:name] if changes.key?(:name)
      assign_scan_context(changes[:scan_context_id]) if changes.key?(:scan_context_id)
      merge_settings(changes[:settings]) if changes[:settings]
      self.operator = user if changes[:take_over]

      turning_on = settings["show_freedom_waiver"] == true && (moved || !freedom_waiver_was_shown)
      if turning_on && !self.class.may_show_freedom_waiver?(user, event)
        # A move drops the setting rather than failing, unless it was asked for.
        if moved && !changes[:settings]&.to_h&.stringify_keys&.key?("show_freedom_waiver")
          self.settings = settings.merge("show_freedom_waiver" => false)
        else
          @unpermitted_freedom_waiver = true
        end
      end

      save
    end
  ensure
    # What validation was told about this one change, not the next.
    @unpermitted_freedom_waiver = @unknown_scan_context = false
    @invalid_settings = nil
  end

  # Merges setting changes into what is set. Values arrive from JSON or from a
  # form, so they are cast here; ones that can't be are reported by validation.
  def merge_settings(changes)
    merged = settings.dup
    @invalid_settings = []

    changes.to_h.stringify_keys.each do |key, value|
      unless SETTING_KEYS.include?(key)
        @invalid_settings << "#{key} is not a reader setting"
        next
      end

      if value.nil? || value == ""
        merged.delete(key)
        next
      end

      cast = cast_setting(key, value)
      if cast.nil?
        @invalid_settings << INVALID_SETTING_MESSAGES.fetch(key)
      else
        merged[key] = cast
      end
    end

    self.settings = merged
  end

  private

  INVALID_SETTING_MESSAGES = {
    "brightness" => "Brightness must be a whole number from 0 to 10000",
    "beep" => "Beep must be true or false",
    "offline" => "Offline must be queue or reject",
    "show_group" => "Show group must be true or false",
    "show_freedom_waiver" => "Show freedom waiver must be true or false",
    "result_seconds" => "Result seconds must be a number from 0.5 to 30"
  }.freeze
  private_constant :INVALID_SETTING_MESSAGES

  def cast_setting(key, value)
    case key
    when "brightness"
      number = Integer(value.to_s, exception: false)
      number if number && BRIGHTNESS_RANGE.cover?(number)
    when "result_seconds"
      number = Float(value.to_s, exception: false)
      number.round(2) if number && RESULT_SECONDS_RANGE.cover?(number)
    when "offline"
      value.to_s if OFFLINE_MODES.include?(value.to_s)
    else
      case value.to_s
      when "true", "1" then true
      when "false", "0" then false
      end
    end
  end

  # The reader follows whoever moved it: they answer for its scans at the new
  # event, where the person who paired it may have no access at all.
  def move_to(new_event, by:)
    self.event = new_event
    self.operator = by
    self.scan_context = new_event.scan_contexts.find_by(checks_in: true)
  end

  def assign_scan_context(id)
    if id.blank?
      self.scan_context = nil
    else
      self.scan_context = event.scan_contexts.find_by(id: id)
      @unknown_scan_context = scan_context.nil?
    end
  end

  def scan_context_belongs_to_event
    if @unknown_scan_context || (scan_context && scan_context.event_id != event_id)
      errors.add(:scan_context, "must be one of this event's scan points")
    end
  end

  def settings_are_valid
    Array(@invalid_settings).each { |message| errors.add(:base, message) }
    return unless @unpermitted_freedom_waiver

    errors.add(:base, "Only a safeguarding lead or a global admin can show freedom waivers on a reader")
  end
end
