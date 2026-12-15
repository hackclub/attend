module SlackWorkObjects
  # What someone did inside an incident report's Work Object side panel:
  # posting a comment from the comments tab, or saving a new status from the
  # details tab. Both land exactly as they would from the report page on
  # Attend: an IncidentReportComment by the acting admin (a status change is
  # a comment with new_status), mirrored into the Slack thread, audit-logged.
  #
  # Slack says who acted but can't vouch that they may act on this report,
  # and the report ID comes from the request, so every path authorizes again
  # here. The edit and comment affordances Slack draws are not a permission.
  #
  # #respond returns the body for the HTTP reply (nil for a plain 200).
  class IncidentReportInteraction
    POST_COMMENT = "work-object-post-comment".freeze
    EDIT_COMMENT = "work-object-edit-comment".freeze

    def initialize(payload, slack: SlackService.new)
      @payload = payload.to_h.deep_stringify_keys
      @slack = slack
    end

    def respond
      return unless payload["type"] == "view_submission"

      case view["type"]
      when "entity_comment" then handle_comment
      when "entity_detail" then handle_edit
      end
    end

    private

    attr_reader :payload, :slack

    def view
      payload["view"] || {}
    end

    def trigger_id
      payload["trigger_id"]
    end

    def report
      @report ||= IncidentReportEntity.find_report(view["external_ref"])
    end

    def viewer
      @viewer ||= Viewer.new(payload.dig("user", "id"))
    end

    def handle_comment
      error = comment_refusal
      return acknowledge_error(error) if error

      body = SlackRichText.to_markdown(comment_rich_text).strip
      return acknowledge_error("Write something first.") if body.blank?

      comment = as_viewer do
        report.comments.create!(body: body, user: viewer.user, source: "slack", slack_user_id: viewer.slack_user_id)
      end
      AuditLog.log!(action: :record_create, record: comment, actor: viewer.user,
        changed_fields: { "incident_report_id" => [ nil, report.id ] }, metadata: { via: "slack" })
      notify_slack(comment)

      slack.acknowledge_comment_action(trigger_id: trigger_id, comment: IncidentReportEntity.new(report).comment_payload(comment))
      nil
    end

    def comment_refusal
      if view["callback_id"] == EDIT_COMMENT
        "Comments can't be edited, on Attend or here. Add a new comment instead."
      elsif report.nil?
        "This report isn't on Attend any more."
      elsif !viewer.linked?
        "Sign in to Attend with the Hack Club account linked to this Slack account first."
      elsif !viewer.can_comment?(report)
        "Only global admins can comment on reports to HQ."
      end
    end

    def comment_rich_text
      values = view.dig("state", "values") || {}
      action = values.values.flat_map { |block| block.is_a?(Hash) ? block.values : [] }
        .find { |input| input.is_a?(Hash) && input["type"] == "rich_text_input" }
      action&.dig("rich_text_value")
    end

    def acknowledge_error(message)
      slack.acknowledge_comment_action(trigger_id: trigger_id, error: message)
      nil
    end

    def handle_edit
      return field_error("This report isn't on Attend any more.") if report.nil?
      return field_error("Only global admins can change a report's status.") unless viewer.can_comment?(report)

      new_status = submitted_status
      # Checked here, not left to the enum: the comment callback assigns it
      # and saves without validation, so a forged value would raise.
      return field_error("Pick one of: #{IncidentReport.statuses.keys.map(&:humanize).join(", ")}.") unless IncidentReport.statuses.key?(new_status)

      change_status(new_status) unless new_status == report.status

      metadata = IncidentReportEntity.new(report.reload).details_metadata(editable: true)
      slack.present_entity_details(trigger_id: trigger_id, metadata: metadata)
      nil
    end

    def submitted_status
      status_block = view.dig("state", "values", "status")
      return unless status_block.is_a?(Hash)

      input = status_block["status.input"] || status_block.values.first
      return unless input.is_a?(Hash)

      input.dig("selected_option", "value") || input["value"]
    end

    def change_status(new_status)
      old_status = report.status
      comment = as_viewer do
        report.comments.create!(
          body: "Status changed from Slack.",
          new_status: new_status,
          user: viewer.user,
          source: "slack",
          slack_user_id: viewer.slack_user_id
        )
      end
      AuditLog.log!(action: :record_update, record: report, actor: viewer.user,
        changed_fields: { "status" => [ old_status, new_status ] }, metadata: { via: "slack", comment_id: comment.id })
      notify_slack(comment)
    end

    # Same follow-ups as a comment from the report page: the comment goes into
    # the post's thread, and the card is redrawn for the new status and count.
    def notify_slack(comment)
      return if report.slack_message_ts.blank?

      SendIncidentReportCommentToSlackJob.perform_later(comment.id)
      SendIncidentReportToSlackJob.perform_later(report.id) if comment.new_status.present? || report.slack_work_object?
    end

    def as_viewer(&)
      PaperTrail.request(whodunnit: viewer.user.id.to_s, &)
    end

    def field_error(message)
      { response_action: "errors", errors: { status: message } }
    end
  end
end
