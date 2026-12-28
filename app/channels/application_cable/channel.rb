module ApplicationCable
  class Channel < ActionCable::Channel::Base
    include RecheckedStreams
  end
end
