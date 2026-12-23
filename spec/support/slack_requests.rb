# Signed requests from Slack, for request specs of the endpoints Slack calls
# (events, interactivity). Tag a group `:slack_requests` to stub the app's
# signing secret and bot token and get `post_from_slack`.
module SlackRequests
  SIGNING_SECRET = "test-slack-signing-secret".freeze

  def post_from_slack(path, body:, content_type:, headers: {}, env: {}, timestamp: Time.now.to_i, secret: SIGNING_SECRET)
    signature = "v0=" + OpenSSL::HMAC.hexdigest("SHA256", secret, "v0:#{timestamp}:#{body}")
    post path, params: body, headers: {
      "Content-Type" => content_type,
      "X-Slack-Request-Timestamp" => timestamp.to_s,
      "X-Slack-Signature" => signature
    }.merge(headers), env: env
  end

  def post_slack_event(event, **options)
    post_from_slack("/api/v1/slack/events",
      body: { type: "event_callback", event: event }.to_json, content_type: "application/json", **options)
  end

  def post_slack_interaction(payload, **options)
    post_from_slack("/api/v1/slack/interactions",
      body: URI.encode_www_form(payload: payload.to_json), content_type: "application/x-www-form-urlencoded", **options)
  end

  # The JSON body of the last call to a Slack Web API method.
  def slack_call_body(method)
    request = WebMock::RequestRegistry.instance.requested_signatures.hash.keys
      .select { |signature| signature.uri.host == "slack.com" && signature.uri.path == "/api/#{method}" }.last
    request && JSON.parse(request.body)
  end
end

RSpec.configure do |config|
  config.include SlackRequests, :slack_requests

  config.before(:each, :slack_requests) do
    allow(Rails.application.credentials).to receive(:dig).and_call_original
    allow(Rails.application.credentials).to receive(:dig).with(:slack, :signing_secret).and_return(SlackRequests::SIGNING_SECRET)
    allow(Rails.application.credentials).to receive(:dig).with(:slack, :bot_token).and_return("xoxb-test-token")
  end
end
