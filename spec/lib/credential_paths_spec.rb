require "rails_helper"

RSpec.describe CredentialPaths do
  let(:path) { "/guardian/invite/example-token/step/details" }

  it "takes the secret out of paths that are a way in, and leaves other paths alone" do
    {
      path => "/guardian/invite/[FILTERED]/step/details",
      "https://attend.example.com/guardian/portal/example-token?x=1" => "https://attend.example.com/guardian/portal/[FILTERED]?x=1",
      "/stop/12025550123-abc" => "/stop/[FILTERED]",
      "/event-invites/example-token" => "/event-invites/[FILTERED]",
      "/admin/event_invites/example-token/welcome" => "/admin/event_invites/[FILTERED]/welcome",
      "/slack/connect/example-token" => "/slack/connect/[FILTERED]",
      "/passkit/api/v1/passes/example--payload" => "/passkit/api/v1/passes/[FILTERED]",
      "https://attend.example.com/passkit/api/v1/passes/example--payload/?x=1" => "https://attend.example.com/passkit/api/v1/passes/[FILTERED]/?x=1",
      "/guardian/portals/overview" => "/guardian/portals/overview",
      "/admin/event_invites/new" => "/admin/event_invites/new"
    }.each { |given, expected| expect(described_class.redact(given)).to eq(expected) }
  end

  it "tells a wallet pass download from Wallet's calls to update a pass" do
    download = URI.parse(Passkit::UrlGenerator.new(Passkit::EventTicket, create(:participant_event)).ios).path
    update = "/passkit/api/v1/passes/pass.com.example.attend/00000000-0000-0000-0000-000000000000"

    expect(described_class.redact(%(Started GET "#{download}" for 203.0.113.9))).to eq(
      'Started GET "/passkit/api/v1/passes/[FILTERED]" for 203.0.113.9'
    )
    expect(described_class.redact(update)).to eq(update)
    expect(described_class.redact("/passkit/api/v1/log")).to eq("/passkit/api/v1/log")
  end

  it "covers every route with a token in its path that is a credential" do
    # Public by design: a badge its holder chose to share.
    public_routes = %w[badge_verification]
    routes = Rails.application.routes.routes.select do |route|
      route.path.spec.to_s.match?(/:token\b/) && public_routes.exclude?(route.name) && !route.path.spec.to_s.start_with?("/api/")
    end

    uncovered = routes.map { |route| route.path.spec.to_s.gsub(":token", "example-token").delete_suffix("(.:format)") }
      .reject { |address| described_class.match?(address) }
    expect(uncovered).to be_empty
  end

  it "cleans everything Sentry is sent" do
    configuration = Sentry::Configuration.new
    event = Sentry::ErrorEvent.new(configuration: configuration)
    event.rack_env = (Rack::MockRequest.env_for("https://attend.example.com#{path}", "HTTP_REFERER" => "https://attend.example.com#{path}"))
    event.breadcrumbs = Sentry::BreadcrumbBuffer.new.tap { |buffer| buffer.record(Sentry::Breadcrumb.new(data: { path: path }, message: path)) }
    event.extra = { nested: [ { path: path } ] }

    [ Sentry.configuration.before_send, Sentry.configuration.before_send_transaction ].each do |hook|
      cleaned = hook.call(event.deep_dup, {}).to_h.to_json

      expect(cleaned).to include("https://attend.example.com/guardian/invite/[FILTERED]/step/details")
      expect(cleaned).not_to include("example-token")
    end
  end

  it "cleans the address on a trace's request span, and drops its query string" do
    span = Struct.new(:attributes) do
      def set_attribute(name, value) = attributes[name] = value
    end.new({ "http.target" => "#{path}?invite=secret", "url.path" => path, "url.query" => "invite=secret", "http.method" => "GET" })

    described_class::SpanProcessor.new.on_start(span, nil)

    expect(span.attributes).to eq("http.target" => "/guardian/invite/[FILTERED]/step/details?[FILTERED]",
      "url.path" => "/guardian/invite/[FILTERED]/step/details", "url.query" => "[FILTERED]", "http.method" => "GET")
  end

  it "keeps mail and phone verification arguments out of the job log" do
    expect(MailDeliveryJob.log_arguments).to be(false)
    expect(StartGuardianPortalVerificationJob.log_arguments).to be(false)
  end
end
