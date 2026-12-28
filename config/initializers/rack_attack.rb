# Throttle counts live in Rails.cache (Solid Cache), read and written per
# request. Off in development and test; specs that need it turn it on.
Rack::Attack.enabled = !Rails.env.local?

class Rack::Attack
  # Health probes hit /up every few seconds from the same node IPs. Counting
  # them means a cache-DB read + locked increment per probe, so a slow cache
  # DB turned into slow (and eventually failing) liveness checks.
  safelist("health-check") { |req| req.path == "/up" }

  READER_POLLING_PATHS = [ "/api/v1/reader_pairings/poll", "/api/v1/reader/heartbeat" ].freeze

  throttle("req/ip", limit: 300, period: 5.minutes) do |req|
    # The Slack events webhook is exempt: it's HMAC-authenticated (Slack
    # signing secret), Slack retries throttled deliveries (amplifying load),
    # and counting it costs a cache read + write on every request.
    next if req.path == "/api/v1/slack/events" && req.post?

    # /docs is a proxy onto a Next.js site: one page view pulls a dozen-odd
    # chunks, none of them under /assets, so reading the docs would burn this
    # budget and lock the reader out of the app itself. It gets its own,
    # looser bucket below rather than no limit at all — it's public, and every
    # request through it costs us a call to Mintlify.
    # A check-in reader polls every few seconds while it waits to be paired
    # and sends a heartbeat every 15 once it is, and a venue's readers all
    # share one address. Both have their own buckets below.
    next if READER_POLLING_PATHS.include?(req.path) && req.post?

    req.ip unless req.path.start_with?("/assets", "/docs")
  end

  throttle("docs/ip", limit: 600, period: 5.minutes) do |req|
    req.ip if req.path.start_with?("/docs")
  end

  throttle("logins/ip", limit: 5, period: 20.seconds) do |req|
    if req.path == "/users/sign_in" && req.post?
      req.ip
    end
  end

  throttle("logins/email", limit: 5, period: 20.seconds) do |req|
    if req.path == "/users/sign_in" && req.post?
      req.params["user"]["email"].to_s.downcase.gsub(/\s+/, "").presence
    end
  end

  # The photos on a guardian's document review page, one request each. They
  # load together, so they'd use up the portal's own limit below.
  guardian_upload = %r{\A/guardian/invite/[^/]+/documents/[^/]+/uploads/[^/]+\z}

  throttle("guardian/invite", limit: 10, period: 1.minute) do |req|
    if req.path.start_with?("/guardian/invite") && req.get? && !req.path.match?(guardian_upload)
      req.ip
    end
  end

  throttle("guardian/uploads", limit: 120, period: 1.minute) do |req|
    req.ip if req.get? && req.path.match?(guardian_upload)
  end

  # Each connect starts an OAuth round trip to GitHub or itch.io.
  throttle("connected_accounts/ip", limit: 20, period: 1.minute) do |req|
    req.ip if req.path.start_with?("/connected_accounts")
  end

  throttle("api/participants", limit: 60, period: 1.minute) do |req|
    if req.path == "/api/v1/participants" && req.post?
      req.ip
    end
  end

  throttle("api/webhooks", limit: 100, period: 1.minute) do |req|
    if req.path.start_with?("/api/v1/webhooks")
      req.ip
    end
  end

  # An event's own registration site. The exchange is server to server, so
  # every participant of an event arrives from that event's one address, and
  # the limit has to hold a registration rush. Each call also costs a request
  # to Hack Club Auth.
  throttle("api/registration_sessions", limit: 300, period: 1.minute) do |req|
    req.ip if req.post? && req.path.match?(%r{\A/api/v1/events/[^/]+/registration_sessions\z})
  end

  # The Registration API is called from participants' browsers, one token
  # each. Keyed on a digest so the token itself never sits in the cache.
  throttle("api/registration/token", limit: 120, period: 1.minute) do |req|
    if req.path.start_with?("/api/v1/registration") && !req.options?
      token = req.get_header("HTTP_AUTHORIZATION").to_s.delete_prefix("Bearer ").strip
      Digest::SHA256.hexdigest(token) if token.present?
    end
  end

  # Check-in readers (see Reader and ReaderPairing). Starting a pairing takes
  # no credential and makes a row each time, so it is the tight one.
  throttle("api/reader_pairings/start", limit: 10, period: 1.minute) do |req|
    req.ip if req.post? && req.path == "/api/v1/reader_pairings"
  end

  # Polls and heartbeats, by address: the secret is in the body or is a token
  # we'd have to look up, and a forged one must not get a bucket of its own.
  # Sized for a venue's worth of readers behind one address. Each pairing is
  # also held to its own polling interval by ReaderPairing#poll!.
  throttle("api/readers/polling", limit: 600, period: 1.minute) do |req|
    req.ip if req.post? && READER_POLLING_PATHS.include?(req.path)
  end

  # Looking a pairing's short code up, on the web or from the app: a code is
  # 8 characters and lasts 15 minutes, and this keeps anyone from guessing.
  throttle("reader_pairings/code", limit: 20, period: 1.minute) do |req|
    req.ip if req.path == "/readers/pair" || req.path.start_with?("/readers/pair/", "/api/v1/reader_pairings/")
  end

  # The hosted signing page, which takes its token in the path.
  throttle("signing/ip", limit: 120, period: 1.minute) do |req|
    req.ip if req.path.start_with?("/sign/")
  end

  blocklist("fail2ban/login") do |req|
    Rack::Attack::Fail2Ban.filter("login-#{req.ip}", maxretry: 10, findtime: 10.minutes, bantime: 1.hour) do
      req.path == "/users/sign_in" && req.post?
    end
  end
end

ActiveSupport::Notifications.subscribe("throttle.rack_attack") do |name, start, finish, request_id, payload|
  Rails.logger.warn "[Rack::Attack] Throttled #{payload[:request].ip} - #{CredentialPaths.redact(payload[:request].path)}"
end
