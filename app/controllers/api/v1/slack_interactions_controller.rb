# Slack's interactivity endpoint: submissions from Work Object side panels
# (a comment, a status change).
#
# Slack tells the person it failed if the reply takes more than 3 seconds,
# even when Attend went on to save their comment, so they post it again. The
# reply goes out first, with only what has to be in it, and the saving and
# the follow-up Slack call run right after it on the same Puma thread
# (rack.after_reply), well inside the life of the request's trigger_id. Where
# the server has no after_reply hook (tests), that work runs before the reply.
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

    interaction = SlackWorkObjects::IncidentReportInteraction.new(payload)
    body = interaction.respond
    after_reply { interaction.follow_up } if interaction.follow_up?

    body ? render(json: body) : head(:ok)
  rescue JSON::ParserError
    head :bad_request
  end

  private

  def after_reply(&work)
    task = -> { Rails.application.executor.wrap { run_follow_up(&work) } }
    hooks = request.env["rack.after_reply"]
    hooks ? hooks << task : task.call
  end

  # Nobody is waiting on this any more, so a failure is logged (at error: a
  # comment someone posted may be stuck) and never raised into Puma.
  def run_follow_up
    yield
  rescue SlackService::Error => e
    Rails.logger.error("[SlackWorkObjects] interaction failed: #{e.message}")
  rescue StandardError => e
    Rails.logger.error("[SlackWorkObjects] interaction failed: #{e.class}: #{e.message}")
    Rails.error.report(e, handled: true, source: "slack_interactions")
  end
end
