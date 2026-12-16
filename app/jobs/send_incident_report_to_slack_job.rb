class SendIncidentReportToSlackJob < ApplicationJob
  queue_as :default

  STATUS_EMOJI = { "open" => "🟦", "in_review" => "🟨", "resolved" => "🟩" }.freeze

  def self.channel_id
    Setting.incident_reports_slack_channel_id ||
      Rails.application.credentials.dig(:incident_reports, :slack_channel_id) ||
      (Rails.env.production? ? "G01DBHPLK25" : "C0834H301MF")
  end

  def perform(incident_report_id)
    report = IncidentReport.find(incident_report_id)
    service = SlackService.new

    if report.slack_message_ts.present? && report.slack_channel_id.present?
      update_post(service, report)
    elsif Setting.incident_reports_slack_work_objects?
      post_work_object(service, report)
    else
      post_blocks(service, report)
    end
  end

  private

  # An update keeps the kind of post the report started with: sending Work
  # Object metadata to an old Block Kit post would leave it with no blocks.
  def update_post(service, report)
    if report.slack_work_object?
      entity = SlackWorkObjects::IncidentReportEntity.new(report)
      service.update_channel_message(
        channel_id: report.slack_channel_id,
        ts: report.slack_message_ts,
        text: entity.text,
        metadata: entity.card_metadata
      )
    else
      service.update_channel_message(
        channel_id: report.slack_channel_id,
        ts: report.slack_message_ts,
        text: blocks_text(report),
        blocks: build_blocks(report)
      )
    end
  end

  # A card with triage details only. Everything else opens in Slack's side
  # panel for global admins whose Hack Club account is linked to their Slack
  # account (SlackWorkObjects::IncidentReportPanel).
  def post_work_object(service, report)
    entity = SlackWorkObjects::IncidentReportEntity.new(report)
    channel_id = self.class.channel_id
    result = service.send_to_channel(channel_id: channel_id, text: entity.text, metadata: entity.card_metadata)

    if result[:success] && result[:ts].present?
      report.update_columns(slack_message_ts: result[:ts], slack_channel_id: channel_id, slack_work_object: true)
    end

    each_dm_recipient do |user_id|
      service.send_dm_with_blocks(user_id: user_id, text: entity.text, metadata: entity.card_metadata)
    end
  end

  def post_blocks(service, report)
    text = blocks_text(report)
    blocks = build_blocks(report)
    channel_id = self.class.channel_id
    result = service.send_to_channel(channel_id: channel_id, text: text, blocks: blocks)

    if result[:success] && result[:ts].present?
      report.update_columns(slack_message_ts: result[:ts], slack_channel_id: channel_id)
    end

    each_dm_recipient do |user_id|
      service.send_dm_with_blocks(user_id: user_id, text: text, blocks: blocks)
    end
  end

  def each_dm_recipient
    Setting.incident_reports_slack_dm_user_id_list.each do |user_id|
      yield user_id
    rescue SlackService::Error => e
      Rails.logger.error("[IncidentReportSlack] DM to #{user_id} failed: #{e.message}")
    end
  end

  def blocks_text(report)
    "Incident report (#{report.priority_code}, #{report.status.humanize}) for #{report.event_name}"
  end

  def build_blocks(report)
    priority_emoji = { "s0" => "🚨", "s1" => "⚠️", "s2" => "📝", "s3" => "🗒️" }[report.priority] || "📝"

    [
      {
        type: "header",
        text: { type: "plain_text", text: "#{priority_emoji} Incident Report", emoji: true }
      },
      {
        type: "section",
        fields: [
          { type: "mrkdwn", text: "*Priority:*\n#{report.priority_label}" },
          { type: "mrkdwn", text: "*Status:*\n#{STATUS_EMOJI[report.status]} #{report.status.humanize}" },
          { type: "mrkdwn", text: "*Type:*\n#{report.incident_type_label}" },
          { type: "mrkdwn", text: "*Event:*\n#{report.event_name}" },
          { type: "mrkdwn", text: "*Reporter:*\n#{report.reporter_name} (#{report.role_label})" }
        ]
      },
      {
        type: "section",
        fields: [
          { type: "mrkdwn", text: "*Email:*\n<mailto:#{report.reporter_email}|#{report.reporter_email}>" },
          { type: "mrkdwn", text: "*Phone:*\n#{report.reporter_phone}" }
        ]
      },
      *(report.medical_emergency? ? [ {
        type: "section",
        text: { type: "mrkdwn", text: "*Emergency services called?* #{report.emergency_services_called? ? 'Yes' : 'No'}" }
      } ] : []),
      {
        type: "section",
        text: { type: "mrkdwn", text: "*Summary:*\n#{report.summary}" }
      },
      {
        type: "actions",
        elements: [
          {
            type: "button",
            text: { type: "plain_text", text: "View on Attend", emoji: true },
            url: IncidentLinks.report_url(report),
            style: "primary"
          }
        ]
      },
      {
        type: "context",
        elements: [
          { type: "mrkdwn", text: "Full details and any attachments were emailed to HQ. This report is confidential." }
        ]
      }
    ]
  end
end
