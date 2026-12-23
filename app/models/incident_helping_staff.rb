class IncidentHelpingStaff < ApplicationRecord
  self.implicit_order_column = "created_at"

  has_paper_trail
  self.table_name = "incident_helping_staff"

  belongs_to :incident
  belongs_to :user

  validate :user_on_event_staff, on: :create

  private

  def user_on_event_staff
    return if incident&.event.nil? || user.nil?

    errors.add(:base, "Staff who helped must be staff on this event") unless user.can_access_event?(incident.event)
  end
end
