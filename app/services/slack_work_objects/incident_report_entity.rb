module SlackWorkObjects
  # An IncidentReport as a Slack Work Object (slack#/entities/incident), in
  # the two shapes Slack asks for:
  #
  # - The card, posted with the message. Everyone who can see the message
  #   sees it (and Slack lets them share it on), so it carries triage only:
  #   priority, status, type, event and when it came in. Never the reporter,
  #   their contact details, the summary or the details.
  # - The side panel, sent to one viewer at a time with entity.presentDetails
  #   once Attend has decided they may read the report. That's where the rest
  #   goes.
  #
  # The card is posted with is_refreshable: false. Slack otherwise rebuilds
  # the card from whatever a side panel answer last carried, which would copy
  # one admin's panel (reporter, contact details) onto the shared card. The
  # card is refreshed by SendIncidentReportToSlackJob instead.
  class IncidentReportEntity
    ENTITY_TYPE = "slack#/entities/incident".freeze
    EXTERNAL_REF_TYPE = "incident_report".freeze
    UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

    LEVEL_TAG_COLORS = { "red" => "red", "amber" => "yellow", "green" => "green", "blue" => "blue" }.freeze
    STATUS_TAG_COLORS = { "open" => "blue", "in_review" => "yellow", "resolved" => "green" }.freeze

    # Slack's own limit on an editable text field is 3000 characters; long
    # reports are cut with a pointer to Attend rather than risk the panel.
    TEXT_LIMIT = 2_900

    COMMENT_SOURCES = { "phone" => "Emergency phone line" }.freeze

    attr_reader :report

    # The report behind an external_ref that Slack hands back. Slack only
    # relays what was posted, but anyone can forge a request to the endpoint
    # that leads here, so this never raises and the caller still authorizes.
    def self.find_report(external_ref)
      ref = external_ref.respond_to?(:to_h) ? external_ref.to_h.stringify_keys : {}
      return unless ref["type"] == EXTERNAL_REF_TYPE

      id = ref["id"].to_s
      IncidentReport.find_by(id: id) if id.match?(UUID)
    end

    def initialize(report)
      @report = report
    end

    # Message text: what notifications show above the card. Same
    # triage-only rule as the card. No link: the card carries it, and a bare
    # Attend link in the text could unfurl a second time beside the card.
    def text
      "#{level_emoji} #{report.priority_code} incident report"
    end

    # For chat.postMessage / chat.update.
    def card_metadata
      { entities: [ card_entity ] }
    end

    def card_entity
      {
        url: report_url,
        external_ref: external_ref,
        entity_type: ENTITY_TYPE,
        is_refreshable: false,
        entity_comments: comments_summary,
        entity_payload: {
          attributes: attributes,
          fields: {
            status: status_field,
            severity: severity_field,
            date_created: { value: report.created_at.to_i }
          },
          custom_fields: triage_fields,
          display_order: %w[severity status incident_type event date_created],
          actions: actions
        }
      }
    end

    # For entity.presentDetails, for a viewer already allowed to read the
    # report. `editable` turns on the status picker (a status change is a
    # comment in Attend, so it follows the comment permission).
    def details_metadata(editable: false)
      {
        entity_type: ENTITY_TYPE,
        url: report_url,
        external_ref: external_ref,
        entity_comments: comments_summary,
        entity_payload: {
          attributes: attributes,
          fields: {
            status: status_field(editable: editable),
            severity: severity_field,
            date_created: { value: report.created_at.to_i },
            date_updated: { value: report.updated_at.to_i }
          },
          custom_fields: triage_fields + detail_fields,
          display_order: %w[severity status incident_type event reporter reporter_email reporter_phone
                            emergency_services_called summary details acknowledged_by attachments
                            date_created date_updated],
          actions: actions
        }
      }
    end

    # One IncidentReportComment for entity.presentComments or
    # entity.acknowledgeCommentAction. Attend has no editing, deleting or
    # threads on report comments, so Slack offers none of them either.
    # Slack caps comment IDs below a UUID's length: entity.presentComments and
    # entity.acknowledgeCommentAction answer invalid_arguments to a 32- or
    # 36-character ID (24 still passes, checked December 2026). So a comment
    # goes by the first 16 hex digits of its UUID, unique enough among one
    # report's comments. Nothing looks a comment up by it: Slack can't edit or
    # delete report comments.
    def self.comment_ref(comment)
      comment.id.delete("-").first(16)
    end

    def comment_payload(comment)
      {
        id: self.class.comment_ref(comment),
        sender: comment_sender(comment),
        timestamp: comment.created_at.to_i,
        url: report_url,
        comment: { value: comment_text(comment), format: "markdown" },
        can_edit: false,
        can_delete: false,
        can_reply: false
      }
    end

    def external_ref
      { id: report.id, type: EXTERNAL_REF_TYPE }
    end

    private

    def report_url
      IncidentLinks.report_url(report)
    end

    def level
      IncidentLevel.find(report.priority)
    end

    def level_emoji
      { "s0" => "🚨", "s1" => "⚠️", "s2" => "📝", "s3" => "🗒️" }[report.priority] || "📝"
    end

    def attributes
      {
        title: { text: "#{report.priority_code} incident report" },
        display_type: "Incident report",
        product_name: "Attend"
      }
    end

    def actions
      { primary_actions: [ { text: "View on Attend", action_id: "incident_report_open", url: report_url } ] }
    end

    def comments_summary
      summary = { count: report.comments.size }
      latest = report.comments.maximum(:created_at)
      summary[:latest_timestamp] = latest.to_i if latest
      summary
    end

    def status_field(editable: false)
      field = {
        value: report.status.humanize,
        tag_color: STATUS_TAG_COLORS[report.status]
      }.compact
      return field unless editable

      field.merge(
        edit: {
          enabled: true,
          select: {
            current_value: report.status,
            static_options: IncidentReport.statuses.keys.map { |status|
              { value: status, text: { type: "plain_text", text: status.humanize } }
            }
          }
        }
      )
    end

    def severity_field
      { value: level&.short_label || report.priority_code, tag_color: LEVEL_TAG_COLORS[level&.color] }.compact
    end

    def triage_fields
      [
        string_field("incident_type", "Type", report.incident_type_label),
        string_field("event", "Event", report.event_name)
      ].compact
    end

    def detail_fields
      [
        string_field("reporter", "Reporter", [ report.reporter_name, report.role_label && "(#{report.role_label})" ].compact.join(" ")),
        report.reporter_email.present? ? { key: "reporter_email", label: "Email", value: report.reporter_email, type: "slack#/types/email" } : nil,
        string_field("reporter_phone", "Phone", report.reporter_phone),
        report.medical_emergency? ? string_field("emergency_services_called", "Emergency services called", report.emergency_services_called? ? "Yes" : "No") : nil,
        string_field("summary", "Summary", truncated(report.summary), long: true),
        string_field("details", "Details", truncated(report.details), long: true),
        report.acknowledgements.any? ? string_field("acknowledged_by", "Acknowledged by", report.acknowledger_names.join(", ")) : nil,
        report.attachments.attached? ? string_field("attachments", "Attachments", "#{report.attachments.count} on Attend", link: report_url) : nil
      ].compact
    end

    def string_field(key, label, value, long: false, link: nil)
      return if value.blank?

      { key: key, label: label, value: value.to_s, type: "string", long: (true if long), link: link }.compact
    end

    def truncated(text)
      return text if text.to_s.length <= TEXT_LIMIT

      "#{text.to_s.first(TEXT_LIMIT)}… (continued on Attend)"
    end

    def comment_sender(comment)
      slack_id = comment.user&.verified_slack_id.presence || comment.slack_user_id.presence
      return { user_id: slack_id } if slack_id

      { text: comment.user&.display_name_or_fallback || COMMENT_SOURCES[comment.source] || "Attend" }
    end

    def comment_text(comment)
      parts = [ comment.body.to_s ]
      parts << "_Changed the status to #{comment.new_status.humanize}._" if comment.new_status.present?
      if comment.attachments.attached?
        parts << "_#{comment.attachments.count} #{"attachment".pluralize(comment.attachments.count)} on Attend._"
      end
      truncated(parts.join("\n\n"))
    end
  end
end
