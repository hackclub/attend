# Runs a real channel against an in-memory pubsub, so a spec can broadcast to an
# open subscription. The stubs in ActionCable::Channel::TestCase record a
# stream's name but never run its delivery.
module LiveStreamHelpers
  class FakeConnection
    attr_reader :current_user, :transmissions, :identifiers, :logger

    def initialize(user)
      @current_user = user
      @identifiers = [ :current_user ]
      @logger = Rails.logger
      @transmissions = []
      @subscribers = Hash.new { |hash, name| hash[name] = [] }
    end

    def transmit(cable_message) = @transmissions << cable_message

    # The server's event loop, pubsub and worker pool, all run inline.
    def server = self
    def config = ActionCable.server.config
    def event_loop = self
    def pubsub = self
    def worker_pool = self
    def post = yield
    def async_invoke(receiver, method, *args, connection:) = receiver.public_send(method, *args)

    def subscribe(name, handler, on_success = nil)
      @subscribers[name] << handler
      on_success&.call
    end

    def subscriptions = self
    def remove_subscription(_channel) = nil

    def unsubscribe(name, handler) = @subscribers[name].delete(handler)

    def broadcast(name, message)
      @subscribers[name].dup.each { |handler| handler.call(ActiveSupport::JSON.encode(message)) }
    end
  end

  Listener = Data.define(:connection) do
    def confirmed? = types.include?("confirm_subscription")
    def rejected? = types.include?("reject_subscription")
    def broadcast(...) = connection.broadcast(...)
    def received = connection.transmissions.filter_map { |sent| sent[:message] }

    private

    def types = connection.transmissions.map { |sent| sent[:type] }
  end

  def listen(user, channel, **params)
    # As the socket does, hold a copy of the user as they were on connecting.
    connection = FakeConnection.new(User.find(user.id))
    channel.new(connection, { channel: channel.name, **params }.to_json, params.with_indifferent_access).subscribe_to_channel
    Listener.new(connection)
  end
end

RSpec.configure do |config|
  config.include LiveStreamHelpers, type: :channel
end
