# Sends a report from the /admin/incidents queue to the fire department
# (Firehouse) Slack channel. Only HQ staff do this, by hand, after triage:
# nothing reaches the channel on its own any more.
#
# Returns :escalated, or :already when the channel already has the report.
# The row lock means two staffers clicking at once post once.
class FireDepartmentEscalation
  attr_reader :report, :user

  def initialize(report:, user:)
    @report = report
    @user = user
  end

  def call
    escalated = false
    report.with_lock do
      next if report.fire_department_escalated?

      # update_columns: the timeline gets the comment below, not a bare
      # "updated the report" version.
      report.update_columns(fire_department_escalated_at: Time.current, fire_department_escalated_by_id: user.id)
      escalated = true
    end
    return :already unless escalated

    comment = report.comments.create!(
      user: user,
      source: "fire_department",
      body: "#{user.display_name_or_fallback} escalated this report to the fire department."
    )
    SendIncidentReportCommentToSlackJob.perform_later(comment.id) if report.slack_message_ts.present?
    SendIncidentReportToFireDepartmentJob.perform_later(report.id)
    :escalated
  end
end
