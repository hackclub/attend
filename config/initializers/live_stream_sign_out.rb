# A socket keeps the user it was opened with, so signing out closes theirs. Tabs
# and devices still signed in reconnect by themselves.
Warden::Manager.before_logout do |user, _auth, _opts|
  ActionCable.server.remote_connections.where(current_user: user).disconnect if user
rescue => e
  # Signing out has to work even if the cable database doesn't.
  Rails.logger.error("[LiveStreams] Could not close connections for user #{user.id}: #{e.class} - #{e.message}")
  Sentry.capture_exception(e) if defined?(Sentry)
end
