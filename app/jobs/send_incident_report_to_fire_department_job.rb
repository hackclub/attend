# Posts a report HQ staff escalated (FireDepartmentEscalation) to the fire
# department (Firehouse) channel.
#
# A report filed from an event incident log posts that log entry's card, so
# the thread stays tied to the incident: edits and comments follow it there,
# and replies come back to the event team's log (ProcessSlackIncidentReplyJob).
# A public-form report has no log entry, so it gets a short card that links
# back to the report on Attend.
class SendIncidentReportToFireDepartmentJob < ApplicationJob
  queue_as :default

  def self.channel_id
    SendIncidentToSlackJob::CONDUCT_CHANNEL_ID
  end

  def perform(incident_report_id)
    report = IncidentReport.find(incident_report_id)
    return if report.fire_department_slack_ts.present?

    incident = report.incident
    if incident && report.fire_department_escalated_by
      SendIncidentToSlackJob.perform_now(incident.id, report.fire_department_escalated_by_id) if incident.slack_message_ts.blank?
      report.update_columns(fire_department_slack_ts: incident.reload.slack_message_ts)
    else
      post_report(report)
    end
  end

  private

  def post_report(report)
    result = SlackService.new.send_to_channel(
      channel_id: self.class.channel_id,
      text: "Incident report (#{report.priority_code}) for #{InlineMarkup.escape(report.event_name)}: #{InlineMarkup.escape(report.summary)}",
      blocks: build_blocks(report)
    )
    report.update_columns(fire_department_slack_ts: result[:ts]) if result[:success] && result[:ts].present?
  end

  def build_blocks(report)
    sent_by = report.fire_department_escalated_by
    [
      { type: "header", text: { type: "plain_text", text: "🚨 Incident Report", emoji: true } },
      {
        type: "section",
        fields: [
          { type: "mrkdwn", text: "*Event:*\n#{InlineMarkup.escape_within(report.event_name, 1_900)}" },
          { type: "mrkdwn", text: "*Level:*\n#{report.priority_label}" },
          { type: "mrkdwn", text: "*Type:*\n#{report.incident_type_label}" },
          { type: "mrkdwn", text: "*Status:*\n#{report.status.humanize}" }
        ]
      },
      { type: "section", text: { type: "mrkdwn", text: "*Summary:*\n#{InlineMarkup.escape_within(report.summary, 2_900)}" } },
      {
        type: "actions",
        elements: [
          { type: "button", text: { type: "plain_text", text: "View on Attend", emoji: true }, url: IncidentLinks.report_url(report), style: "primary" }
        ]
      },
      {
        type: "context",
        elements: [
          { type: "mrkdwn", text: "Escalated by #{sent_by ? mention(sent_by) : 'Hack Club HQ'} • Filed through the public incident form" }
        ]
      }
    ]
  end

  def mention(user)
    slack_id = user.oidc_claims&.dig("slack_id") || user.participant&.slack_user_id
    slack_id.present? ? "<@#{slack_id}>" : InlineMarkup.escape(user.display_name_or_fallback)
  end
end
