class IncidentParticipant < ApplicationRecord
  self.implicit_order_column = "created_at"

  has_paper_trail

  belongs_to :incident
  belongs_to :participant_event

  NOT_ON_EVENT = "Participants must be registered for this event".freeze

  validate :participant_event_on_incident_event, on: :create

  private

  def participant_event_on_incident_event
    return if incident.nil? || participant_event.nil?

    errors.add(:base, NOT_ON_EVENT) if participant_event.event_id != incident.event_id
  end
end
