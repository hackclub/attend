# Throttle counts live in Rails.cache (Solid Cache), read and written per
# request. Off in development and test; specs that need it turn it on.
Rack::Attack.enabled = !Rails.env.local?

class Rack::Attack
  class Request
    # The id of the paired check-in reader whose token this request carries,
    # or nil. Looked up once a request, and only for a bearer token shaped
    # like a reader's. A made-up or unpaired token names no reader, so it is
    # counted by address like any other request and never gets a bucket of its
    # own to fill.
    def reader_id
      return @reader_id if defined?(@reader_id)

      token = get_header("HTTP_AUTHORIZATION").to_s.delete_prefix("Bearer ").strip
      @reader_id = (Reader.find_by_token(token)&.id if token.start_with?(Reader::TOKEN_PREFIX))
    rescue ActiveRecord::ActiveRecordError
      # The request is about to fail on its own; count it by address.
      @reader_id = nil
    end

    def reader_scan?
      post? && path.match?(%r{\A/api/v1/events/[^/]+/scans\z})
    end
  end

  # Health probes hit /up every few seconds from the same node IPs. Counting
  # them means a cache-DB read + locked increment per probe, so a slow cache
  # DB turned into slow (and eventually failing) liveness checks.
  safelist("health-check") { |req| req.path == "/up" }

  READER_PAIRING_POLL_PATH = "/api/v1/reader_pairings/poll".freeze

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
    next if req.path.start_with?("/assets", "/docs")

    # A venue's check-in readers all share one address: twenty of them send
    # 400 heartbeats in five minutes before anyone has scanned anything. A
    # reader waiting to be paired is counted by address in its own bucket
    # below, and a paired one is counted by reader instead of by address.
    next if req.path == READER_PAIRING_POLL_PATH && req.post?
    next if req.reader_id

    req.ip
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

  # Polls from readers waiting to be paired, by address: they have no token
  # yet, and the secret they poll with is in the body. Sized for a venue's
  # worth of readers behind one address. Each pairing is also held to its own
  # polling interval by ReaderPairing#poll!.
  throttle("api/reader_pairings/poll", limit: 600, period: 1.minute) do |req|
    req.ip if req.post? && req.path == READER_PAIRING_POLL_PATH
  end

  # A paired reader is counted on its own, whatever address it calls from.
  #
  # Scans: live traffic is a tap every few seconds, but a reader that comes
  # back online sends its whole queue one scan after another, a few hundred
  # in seconds. 300 a minute lets that through in one go and still bounds a
  # leaked token. A reader that is refused stops and tries again with its next
  # heartbeat, giving up on a scan after 50 tries (about 12 minutes), so the
  # window has to stay well under that: at a minute it costs four tries.
  throttle("api/reader/scans", limit: 300, period: 1.minute) do |req|
    req.reader_id if req.reader_scan?
  end

  # Everything else a reader sends: a heartbeat every 15 seconds and the
  # check-in codes every 5 minutes, about 4 a minute. Kept apart from scans so
  # a reader that has used up its scans still reports in, and still hears
  # that it was unpaired or paused.
  throttle("api/reader/requests", limit: 60, period: 1.minute) do |req|
    req.reader_id unless req.reader_scan?
  end

  # Looking a pairing's short code up or refusing it, on the web or from the
  # app: a code is 8 characters and lasts 15 minutes, and this keeps anyone
  # from guessing. A reader's own polls share the API path's prefix and are
  # not lookups.
  throttle("reader_pairings/code", limit: 20, period: 1.minute) do |req|
    web = req.path == "/readers/pair" || req.path.start_with?("/readers/pair/")
    api = req.path.start_with?("/api/v1/reader_pairings/") && (req.get? || req.path.end_with?("/deny"))

    req.ip if web || api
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
