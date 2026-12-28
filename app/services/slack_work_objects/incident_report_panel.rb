module SlackWorkObjects
  # Answers Slack when someone opens an incident report's Work Object side
  # panel (entity_details_requested) or its comments tab
  # (entity_comments_requested). Each answer is for that one viewer:
  #
  # - no Attend account behind their Slack ID: ask them to sign in
  # - an account that may not read reports to HQ: "restricted"
  # - a global admin: the whole report, and comments
  class IncidentReportPanel
    DEFAULT_COMMENTS_PAGE = 50
    MAX_COMMENTS_PAGE = 100 # entity.presentComments' own limit

    def initialize(event, slack: SlackService.new)
      @event = event.to_h.deep_stringify_keys
      @slack = slack
    end

    def respond
      case event["type"]
      when "entity_details_requested" then present_details
      when "entity_comments_requested" then present_comments
      end
    end

    private

    attr_reader :event, :slack

    def trigger_id
      event["trigger_id"]
    end

    def report
      @report ||= IncidentReportEntity.find_report(event["external_ref"])
    end

    def viewer
      @viewer ||= Viewer.new(event["user"])
    end

    def present_details
      if report.nil?
        slack.present_entity_details(trigger_id: trigger_id, error: { status: "not_found" })
      elsif !viewer.linked?
        slack.present_entity_details(trigger_id: trigger_id, user_auth_required: true, user_auth_url: viewer.sign_in_url)
      elsif !viewer.can_view?(report)
        slack.present_entity_details(trigger_id: trigger_id, error: { status: "restricted" })
      else
        metadata = IncidentReportEntity.new(report).details_metadata(editable: viewer.can_comment?(report))
        slack.present_entity_details(trigger_id: trigger_id, metadata: metadata)
        AuditLog.log_view_later(record: report, actor: viewer.user, metadata: { via: "slack" })
      end
    end

    def present_comments
      if report.nil?
        slack.present_entity_comments(trigger_id: trigger_id)
      elsif !viewer.linked?
        slack.present_entity_comments(trigger_id: trigger_id, user_auth_required: true, user_auth_url: viewer.sign_in_url)
      elsif !viewer.can_view?(report) || event["thread_root_id"].present?
        # Nobody else's comments for someone who can't read the report, and
        # report comments have no threads to open.
        slack.present_entity_comments(trigger_id: trigger_id, can_post_comment: viewer.can_comment?(report))
      else
        present_comment_page
      end
    end

    def present_comment_page
      offset = event["cursor"].to_s.match?(/\A\d+\z/) ? event["cursor"].to_i : 0
      limit = event["limit"].to_i.positive? ? [ event["limit"].to_i, MAX_COMMENTS_PAGE ].min : DEFAULT_COMMENTS_PAGE

      page = report.comments.with_attached_attachments.includes(:user)
        .reorder(:created_at).offset(offset).limit(limit + 1).to_a
      entity = IncidentReportEntity.new(report)
      next_cursor = (offset + limit).to_s if page.size > limit

      slack.present_entity_comments(
        trigger_id: trigger_id,
        comments: page.first(limit).map { |comment| entity.comment_payload(comment) },
        can_post_comment: viewer.can_comment?(report),
        cursor: next_cursor
      )
    end
  end
end
