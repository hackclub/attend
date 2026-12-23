class EventScansChannel < ApplicationCable::Channel
  def subscribed
    event = Event.find_by(id: params[:event_id])
    return reject unless event

    stream_while_allowed("event_scans_#{event.id}") { |user| user.can_view_participants?(event) }
  end

  def unsubscribed
  end
end
