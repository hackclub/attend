class SlackSyncChannel < ApplicationCable::Channel
  def subscribed
    event = Event.find_by(id: params[:event_id])
    return reject unless event

    stream_while_allowed("slack_sync_#{event.id}") { |user| user.can_access_event?(event) }
  end

  def unsubscribed
  end
end
