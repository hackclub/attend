class Scan < ApplicationRecord
  include TravelCalendarCacheInvalidatable

  self.implicit_order_column = "created_at"

  belongs_to :participant_event, touch: true
  belongs_to :user
  belongs_to :scan_context
  # The check-in reader that made the scan, when one did. `user` is then the
  # staff member answering for that reader (Reader#operator).
  belongs_to :reader, optional: true

  has_one :participant, through: :participant_event
  has_one :event, through: :participant_event

  # How a check-in reader set up with a staff token (not paired in Attend)
  # marks its scans: the firmware sets client_scan_id to "pm3:<slug>:<uuid>",
  # <slug> being the reader's name in lower case with dashes. Nothing else
  # about such a scan says a reader made it. A paired reader's scans carry the
  # reader itself (and the same kind of id).
  READER_SCAN_ID_PREFIX = "pm3".freeze
  READER_SLUG_FORMAT = /\A[a-z0-9]+(?:-[a-z0-9]+)*\z/
  READER_SLUG_MAX_LENGTH = 32

  validates :scanned_at, presence: true
  validates :client_scan_id, uniqueness: true, allow_nil: true

  scope :recent, -> { order(scanned_at: :desc) }
  scope :for_event, ->(event) { joins(:participant_event).where(participant_events: { event_id: event.id }) }
  scope :for_check_in, -> { joins(:scan_context).where(scan_contexts: { checks_in: true }) }
  scope :for_travel_pickup, -> { joins(:scan_context).where(scan_contexts: { is_travel_pickup: true }) }
  scope :for_travel_pickup_or_check_in, -> { joins(:scan_context).where(scan_contexts: { is_travel_pickup: true }).or(joins(:scan_context).where(scan_contexts: { checks_in: true })) }
  scope :for_context, ->(context) { where(scan_context: context) }
  # Scans that place a participant somewhere (every kind but tracking only).
  # A subquery, not a join, so eager loading can't drop the rows it filters.
  scope :placing, -> { where(scan_context_id: ScanContext.unscoped.placing.select(:id)) }
  # Scans a check-in reader made: a paired one, or one set up with a token.
  scope :made_by_reader, -> {
    where("scans.reader_id IS NOT NULL OR scans.client_scan_id LIKE ?", "#{READER_SCAN_ID_PREFIX}:_%:_%")
  }
  # Scans made by the token reader with this slug. A paired reader's scans
  # are found by reader_id, whatever name it scanned under.
  scope :made_by_token_reader, ->(slug) {
    where(reader_id: nil).where("scans.client_scan_id LIKE ?", "#{READER_SCAN_ID_PREFIX}:#{Scan.sanitize_sql_like(slug.to_s)}:_%")
  }

  after_create_commit :broadcast_scan
  after_destroy :record_removal

  def self.reader_slug?(value)
    value.is_a?(String) && value.length <= READER_SLUG_MAX_LENGTH && value.match?(READER_SLUG_FORMAT)
  end

  # The earliest scan of each person at each scan point among `scans`, keyed
  # by [ participant_event_id, scan_context_id ]. "Earliest" as ScanRecorder
  # means it: by when the scan happened, not by when it reached Attend. One
  # query for a whole page.
  def self.earliest_by_person_and_context(scans)
    pairs = scans.map { |scan| [ scan.participant_event_id, scan.scan_context_id ] }.uniq
    return {} if pairs.empty?

    unscoped
      .where(participant_event_id: pairs.map(&:first).uniq, scan_context_id: pairs.map(&:last).uniq)
      .select("DISTINCT ON (scans.participant_event_id, scans.scan_context_id) scans.id, scans.participant_event_id, scans.scan_context_id, scans.scanned_at")
      .order(:participant_event_id, :scan_context_id, :scanned_at, :created_at, :id)
      .index_by { |scan| [ scan.participant_event_id, scan.scan_context_id ] }
  end

  private

  # Leaves the scan's id behind for clients following the event's scans, who
  # would otherwise go on showing it (see ScanRemoval). An insert with no
  # callbacks: this runs once per scan when a whole event is deleted.
  def record_removal
    event_id = participant_event&.event_id
    return unless event_id

    ScanRemoval.insert({ event_id: event_id, scan_id: id, created_at: Time.current })
  end

  def travel_calendar_event_ids
    participant_event_ids = [ participant_event_id, saved_change_to_participant_event_id&.first ].compact
    ParticipantEvent.where(id: participant_event_ids).distinct.pluck(:event_id)
  end

  # Only what the scanner page lists. The device that scanned gets the person's
  # status and safety flags in its own response.
  def broadcast_scan
    # One message for every listener, so what someone with no say would see.
    worker = event.worker_hidden_from?(user, nil) ? user.email : user.name

    ActionCable.server.broadcast(
      "event_scans_#{event.id}",
      {
        scan_id: id,
        scanned_at: scanned_at.iso8601,
        # A reader's scan names the reader, then the person it scans for.
        scanned_by: reader ? "#{reader.name} (reader, for #{worker})" : worker,
        participant: { display_name: participant.display_name }
      }
    )
  end
end
