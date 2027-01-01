# Addresses whose path is itself the way in: whoever has a guardian portal
# link, an event invite, a hosted signing link, a wallet pass download or a
# "Stop texts" link can use it. Rails filters
# parameters named "token" but prints paths as they came, so everything that
# records an address (logs, Sentry, traces) runs it through .redact.
#
# A new route with a secret or a phone number in its path belongs in PATTERN.
module CredentialPaths
  PATTERN = %r{
    (?<prefix>/(?:guardian/(?:invite|portal)|event-invites|stop|slack/connect|sign)/)[^/?\#\s"]+ |
    (?<prefix>/admin/event_invites/)[^/?\#\s"]+(?=/(?:welcome|accept)) |
    # An Apple Wallet download link. Not Wallet's own update calls, which go on
    # to a serial number and carry their token in a header.
    (?<prefix>/passkit/api/v1/passes/)[^/?\#\s"]++(?!/[^?\#\s"])
  }x

  FILTERED = "[FILTERED]".freeze

  def self.match?(path)
    PATTERN.match?(path.to_s)
  end

  # Pages that analytics and the docs assistant, which both see the address and
  # the content, stay off: the paths above, everything in the guardian portal,
  # and a participant's invitation link. Turbo is off on them too (the layouts'
  # <body>): it would start the next page's scripts in the same document, and
  # Back would then show them this address.
  def self.private_page?(request)
    match?(request.path) || request.path.start_with?("/guardian/") || request.query_parameters.key?("invite")
  end

  # Strings come back redacted, inside hashes and arrays too; anything else
  # comes back as it was.
  def self.redact(value)
    case value
    when String then value.valid_encoding? ? value.gsub(PATTERN) { "#{$~[:prefix]}#{FILTERED}" } : value
    when Hash then value.transform_values { |item| redact(item) }
    when Array then value.map { |item| redact(item) }
    else value
    end
  end

  # An error or transaction on its way to Sentry (config/initializers/sentry.rb).
  def self.redact_sentry_event(event)
    if event.request
      event.request.url = redact(event.request.url)
      event.request.headers = redact(event.request.headers)
    end
    event.transaction = redact(event.transaction)
    event.extra = redact(event.extra)
    event.contexts = redact(event.contexts)
    event.breadcrumbs&.each do |crumb|
      crumb.data = redact(crumb.data)
      crumb.message = redact(crumb.message)
    end
    event.spans = redact(event.spans) if event.respond_to?(:spans)
    event
  end

  # The path in Rails' "Started GET ..." line, and in the controller events
  # that Sentry keeps as breadcrumbs.
  module FilteredPath
    def filtered_path
      CredentialPaths.redact(super)
    end
  end

  # Cleans the address the Rack instrumentation puts on each request's span
  # (config/initializers/opentelemetry.rb). It exports the query string as it
  # came, so that goes entirely.
  class SpanProcessor
    PATH_ATTRIBUTES = %w[http.target http.url url.path url.full].freeze

    def on_start(span, _parent_context)
      PATH_ATTRIBUTES.each do |name|
        value = span.attributes&.dig(name)
        span.set_attribute(name, CredentialPaths.redact(value).sub(/\?.*/m, "?#{FILTERED}")) if value
      end
      span.set_attribute("url.query", FILTERED) if span.attributes&.key?("url.query")
    end

    def on_finish(_span) = nil
    def force_flush(timeout: nil) = 0
    def shutdown(timeout: nil) = 0
  end
end
