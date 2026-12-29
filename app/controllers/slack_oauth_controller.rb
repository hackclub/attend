# Links a participant's Slack account. The link carries which registration it
# was made for, but it can be forwarded, so it never stands in for the person:
# they have to be signed in as that participant, from start to finish.
class SlackOauthController < ApplicationController
  STATE_TTL = 1.hour

  before_action :authenticate_user!, only: [ :connect, :callback ]

  def connect
    participant_event = ParticipantEvent.find_signed(params[:token], purpose: :slack_connect)

    if participant_event.nil?
      redirect_to slack_error_path, alert: "Invalid or expired link."
      return
    end

    unless own_registration?(participant_event)
      redirect_to slack_error_path,
        alert: "This link is for a different Attend account. Sign in with the account you registered with, then open the link again."
      return
    end

    state = SecureRandom.urlsafe_base64(32)
    session[:slack_link] = {
      "state" => state,
      "participant_event_id" => participant_event.id,
      "issued_at" => Time.current.to_i
    }

    redirect_to SlackService.new.authorization_url(state: state, redirect_uri: slack_oauth_callback_url),
      allow_other_host: true
  end

  def callback
    link = session.delete(:slack_link)
    participant_event = ParticipantEvent.find_by(id: link["participant_event_id"]) if valid_link?(link)

    unless participant_event && own_registration?(participant_event)
      redirect_to slack_error_path, alert: "Invalid or expired link."
      return
    end

    slack_service = SlackService.new

    begin
      result = slack_service.exchange_code_for_token(
        code: params[:code],
        redirect_uri: slack_oauth_callback_url
      )

      # Skip validations: pre-existing invalid data on the participant (e.g. a
      # legacy phone number) must not block linking Slack.
      participant = participant_event.participant
      participant.slack_user_id = result[:slack_user_id]
      participant.save!(validate: false)

      # Saving a new ID queues an invite to the channel of every event they've
      # completed (Participant#invite_to_slack_channels); linking the same
      # account again asks for this event's once more. The job decides who
      # gets in: only completed registrations, and nobody who's banned.
      InviteToEventSlackChannelJob.perform_later(participant_event.id) unless participant.saved_change_to_slack_user_id?

      # Everyone may link: a banned person's Slack ID is worth recording (it's
      # how later ban matching finds them). They're told the link worked and
      # nothing more — their ban isn't ours to announce here.
      if participant_event.complete? && participant_event.event.slack_channel_id.present? && !participant_event.participant_banned?
        redirect_to slack_success_path, notice: "Slack connected! You'll be added to the event channel shortly."
      else
        redirect_to slack_success_path, notice: "Slack account linked successfully!"
      end
    rescue SlackService::Error => e
      Rails.logger.error("[SlackOAuth] Error: #{e.message}")
      redirect_to slack_error_path, alert: "Failed to connect Slack: #{e.message}"
    end
  end

  def success
  end

  def error
  end

  private

  def own_registration?(participant_event)
    participant_event.participant.user_id == current_user.id
  end

  def valid_link?(link)
    link.is_a?(Hash) &&
      link["issued_at"].to_i > STATE_TTL.ago.to_i &&
      ActiveSupport::SecurityUtils.secure_compare(params[:state].to_s, link["state"].to_s)
  end
end
