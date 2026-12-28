# Turbo's own channel is the one that checks access, not a channel of ours next
# to it, so a stream name can't be taken to the unchecked one instead.
Rails.application.config.to_prepare do
  Turbo::StreamsChannel.prepend(TurboStreamAccess)
end
