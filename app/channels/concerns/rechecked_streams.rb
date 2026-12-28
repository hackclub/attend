# Streaming that ends when the subscriber's access does. A subscription can
# outlive the role that allowed it by as long as the tab stays open, so the rule
# is asked again before each delivery, with the user read afresh.
module RecheckedStreams
  extend ActiveSupport::Concern

  private

  # The block gets a User and answers whether they may receive this stream.
  def stream_while_allowed(broadcasting, &allowed)
    return reject unless allowed.call(current_user)

    stream_from(broadcasting, coder: ActiveSupport::JSON) do |message|
      # Not current_user, which the connection keeps, memoized roles included.
      viewer = User.find_by(id: current_user.id)

      if viewer && allowed.call(viewer)
        transmit(message)
      else
        stop_stream_from(broadcasting)
      end
    end
  end
end
