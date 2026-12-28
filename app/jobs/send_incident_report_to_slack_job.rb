class SendIncidentReportToSlackJob < ApplicationJob
  queue_as :default

  STATUS_EMOJI = { "open" => "🟦", "in_review" => "🟨", "resolved" => "🟩" }.freeze

  # HQ's own channel for reports, or nil when none is set: then responders get
  # the email and the DM, and no channel gets anything. Never the fire
  # department's channel, whose members aren't picked to read reports; it
  # hears about one only when HQ escalates it (FireDepartmentEscalation).
  def self.channel_id
    [ Setting.incident_reports_slack_channel_id, Rails.application.credentials.dig(:incident_reports, :slack_channel_id) ]
      .find { |id| id.present? && !fire_department_channel?(id) }
  end

  def self.fire_department_channel?(channel_id)
    channel_id.to_s.strip == SendIncidentReportToFireDepartmentJob.channel_id
  end

  def perform(incident_report_id)
    report = IncidentReport.find(incident_report_id)
    service = SlackService.new

    if report.slack_message_ts.present? && report.slack_channel_id.present?
      # Posted there before the fire department's channel was ruled out.
      return if self.class.fire_department_channel?(report.slack_channel_id)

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
    if (channel_id = self.class.channel_id)
      result = service.send_to_channel(channel_id: channel_id, text: entity.text, metadata: entity.card_metadata)

      if result[:success] && result[:ts].present?
        report.update_columns(slack_message_ts: result[:ts], slack_channel_id: channel_id, slack_work_object: true)
      end
    end

    each_dm_recipient do |user_id|
      service.send_dm_with_blocks(user_id: user_id, text: entity.text, metadata: entity.card_metadata)
    end
  end

  def post_blocks(service, report)
    text = blocks_text(report)
    blocks = build_blocks(report)
    if (channel_id = self.class.channel_id)
      result = service.send_to_channel(channel_id: channel_id, text: text, blocks: blocks)

      if result[:success] && result[:ts].present?
        report.update_columns(slack_message_ts: result[:ts], slack_channel_id: channel_id)
      end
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
    "Incident report (#{report.priority_code}, #{report.status.humanize}) for #{InlineMarkup.escape(report.event_name)}"
  end

  # Plain text when a link would break: a "|" ends the address and starts the
  # label, and an endless address, printed twice, wouldn't fit the field.
  def email_link(email)
    return InlineMarkup.escape_within(email, 1_900) if email.include?("|") || email.length > 254

    escaped = InlineMarkup.escape(email)
    "<mailto:#{escaped}|#{escaped}>"
  end

  # Anyone can file a report, so everything typed into it is escaped: Slack
  # reads <...> as links and channel-wide mentions.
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
          { type: "mrkdwn", text: "*Event:*\n#{InlineMarkup.escape_within(report.event_name, 1_900)}" },
          { type: "mrkdwn", text: "*Reporter:*\n#{InlineMarkup.escape_within(report.reporter_name, 1_900)} (#{report.role_label})" }
        ]
      },
      {
        type: "section",
        fields: [
          { type: "mrkdwn", text: "*Email:*\n#{email_link(report.reporter_email)}" },
          { type: "mrkdwn", text: "*Phone:*\n#{InlineMarkup.escape(report.reporter_phone)}" }
        ]
      },
      *(report.medical_emergency? ? [ {
        type: "section",
        text: { type: "mrkdwn", text: "*Emergency services called?* #{report.emergency_services_called? ? 'Yes' : 'No'}" }
      } ] : []),
      {
        type: "section",
        text: { type: "mrkdwn", text: "*Summary:*\n#{InlineMarkup.escape_within(report.summary, 2_900)}" }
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
