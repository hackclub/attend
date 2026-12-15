# Slack's interactivity endpoint: submissions from Work Object side panels
# (a comment, a status change). Slack is waiting on the person who clicked,
# so the work and the follow-up Slack call happen before replying, and a
# failure toward Slack is logged rather than turned into a retry.
#
# An API controller like the other webhooks: no cookies or session, so no
# forgery protection to skip. Slack's request signature is what lets a
# request in, and who acted comes from Slack's payload, never a session.
class Api::V1::SlackInteractionsController < ActionController::API
  include SlackRequestVerification

  before_action :verify_slack_request

  def create
    payload = JSON.parse(params[:payload].to_s)
    return head :bad_request unless payload.is_a?(Hash)

    body = SlackWorkObjects::IncidentReportInteraction.new(payload).respond
    body ? render(json: body) : head(:ok)
  rescue JSON::ParserError
    head :bad_request
  rescue SlackService::Error => e
    Rails.logger.warn("[SlackWorkObjects] interaction failed: #{e.message}")
    head :ok
  end
end
