class AddEmergencyCallTrackingToIncidentReports < ActiveRecord::Migration[8.1]
  # When HQ's phones were last rung about this report (reports rung about
  # together share the time), and the job that is still ringing them, if one
  # is. See InitiateEmergencyIncidentCallsJob.
  def change
    add_column :incident_reports, :emergency_calls_placed_at, :datetime
    add_column :incident_reports, :emergency_calls_job_id, :string
  end
end
