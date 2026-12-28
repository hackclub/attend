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

  after_create_commit :broadcast_scan

  private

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
