# Which kind of Slack post a report got: the old Block Kit summary, or a Work
# Object card whose details only open for linked global admins. An update has
# to send the same kind back — updating an old post with Work Object metadata
# and no blocks would strip the summary off it.
class AddSlackWorkObjectToIncidentReports < ActiveRecord::Migration[8.1]
  def change
    add_column :incident_reports, :slack_work_object, :boolean, default: false, null: false
  end
end
