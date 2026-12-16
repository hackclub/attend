class Api::V1::SlackEventsController < ApplicationController
  include SlackRequestVerification

  skip_before_action :verify_authenticity_token
  skip_forgery_protection
  skip_before_action :check_maintenance_mode
  skip_before_action :check_impersonation_timeout
  skip_before_action :set_current_attributes

  before_action :verify_slack_request, unless: -> { params[:type] == "url_verification" }

  def create
    case params[:type]
    when "url_verification"
      render json: { challenge: params[:challenge] }
    when "event_callback"
      handle_event(params[:event])
      head :ok
    else
      head :ok
    end
  end

  private

  def handle_event(event)
    case event[:type]
    when "entity_details_requested", "entity_comments_requested"
      handle_work_object_event(event)
    when "message"
      handle_message(event)
    end
  end

  # A viewer opened (or refreshed) an incident report's Work Object side
  # panel. Slack is waiting on that viewer's screen, so this is answered here
  # and not through the queue. A retry means the first answer was too slow
  # and the viewer has moved on, and the panel has a refresh button.
  def handle_work_object_event(event)
    return if request.headers["X-Slack-Retry-Num"].present?

    SlackWorkObjects::IncidentReportPanel.new(event.to_unsafe_h).respond
  rescue SlackService::Error => e
    # Error, not warn: production silences everything below error on this
    # path (config/environments/production.rb), and a failed answer here is
    # a side panel stuck loading for someone.
    Rails.logger.error("[SlackWorkObjects] #{event[:type]} failed: #{e.message}")
  end

  def handle_message(event)
    return unless event[:thread_ts].present?
    return unless event[:text]&.start_with?("?")

    ProcessSlackIncidentReplyJob.perform_later(
      channel_id: event[:channel],
      thread_ts: event[:thread_ts],
      message_ts: event[:ts],
      user_id: event[:user],
      text: event[:text]
    )
  end
end
