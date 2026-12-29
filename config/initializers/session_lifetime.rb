# Web sessions live in the cookie, so nothing on the server ever forgets one: a
# copy would work for good. Record when each session was signed in, and end it
# after MAXIMUM. (User#end_all_sessions! is the way to end them sooner.)
#
# Sessions from before this was recorded don't say when they started, and a
# copy of one never will. They go by when the user last signed in, which the
# server knows.
module SessionLifetime
  MAXIMUM = 30.days
  KEY = "signed_in_at"

  def self.stamp(warden, at = Time.current)
    warden.session(:user)[KEY] = at.to_i
  end

  def self.signed_in_at(warden, user)
    recorded = warden.session(:user)[KEY]
    recorded ? Time.zone.at(recorded) : user.current_sign_in_at
  end

  def self.over?(warden, user)
    started = signed_in_at(warden, user)
    started.nil? || started < MAXIMUM.ago
  end
end

Warden::Manager.after_set_user scope: :user do |user, warden, options|
  if options[:event] != :fetch
    SessionLifetime.stamp(warden)
  elsif SessionLifetime.over?(warden, user)
    warden.logout
  end
end
