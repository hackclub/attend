# Escalating a report to the fire department channel is now a manual action
# for HQ staff on /admin/incidents. Record who did it, when, and the Slack
# post, so it happens once.
class AddFireDepartmentEscalationToIncidentReports < ActiveRecord::Migration[8.1]
  def change
    add_column :incident_reports, :fire_department_escalated_at, :datetime
    add_reference :incident_reports, :fire_department_escalated_by, type: :uuid, foreign_key: { to_table: :users }, index: false
    add_column :incident_reports, :fire_department_slack_ts, :string
  end
end
