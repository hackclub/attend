class SendIncidentReportCommentToSlackJob < ApplicationJob
  queue_as :default

  def perform(comment_id)
    comment = IncidentReportComment.find(comment_id)
    report = comment.incident_report

    return unless report.slack_message_ts.present? && report.slack_channel_id.present?
    # HQ's notes stay out of a thread its earlier post left there.
    return if SendIncidentReportToSlackJob.fire_department_channel?(report.slack_channel_id)

    text = if comment.source == "fire_department"
      # Says only that it happened, so it is safe on a Work Object thread too.
      "🚒 *#{commenter_name(comment.user)}* escalated this report to the fire department."
    elsif report.slack_work_object?
      work_object_ping(comment)
    else
      "#{build_comment_text(comment)}\n\n<#{IncidentLinks.report_url(report)}|View on Attend>"
    end

    SlackService.new.send_to_channel(channel_id: report.slack_channel_id, text: text, thread_ts: report.slack_message_ts)
  end

  private

  # A Work Object post keeps the report behind the side panel, which only
  # linked global admins can open. Anyone in the channel can read the thread,
  # so it only says something happened: no comment text, no file names, and
  # for a phone acknowledgement no caller name or number. The commenter goes
  # by name, not an @-mention: a mention pinged them about their own comment.
  def work_object_ping(comment)
    return "📞 An emergency call about this report was acknowledged. Open the report to see who." if comment.source == "phone"

    status_text = comment.new_status.present? ? " and changed the status to *#{comment.new_status.humanize}*" : ""
    "💬 *#{commenter_name(comment.user)}* commented#{status_text}. Open the report to read it."
  end

  def commenter_name(user)
    InlineMarkup.escape(user&.display_name_or_fallback || "Someone")
  end

  def mention_for(user)
    slack_id = user&.oidc_claims&.dig("slack_id") || user&.participant&.slack_user_id
    slack_id.present? ? "<@#{slack_id}>" : commenter_name(user)
  end

  def build_comment_text(comment)
    mention = mention_for(comment.user)

    status_text = comment.new_status.present? ? " and changed status to *#{comment.new_status.humanize.titleize}*" : ""

    text = "💬 #{mention} commented#{status_text}:\n\n#{InlineMarkup.escape(comment.body)}"

    if comment.attachments.attached?
      files = comment.attachments.map { |a| "• #{InlineMarkup.escape(a.filename)}" }.join("\n")
      text += "\n\n📎 *#{comment.attachments.count} #{"attachment".pluralize(comment.attachments.count)}:*\n#{files}"
    end

    text
  end
end
