require "rails_helper"

# A reader stands in a public place and its storage can be pulled out, so its
# token is assumed to leak. This walks every route under /api and checks the
# token opens exactly three of them: anywhere else it must do no better than
# a made-up one.
RSpec.describe "What a reader token reaches", type: :request do
  ALLOWED = [
    [ "POST", "/api/v1/reader/heartbeat" ],
    [ "GET", "/api/v1/events/:event_id/checkin_codes" ],
    [ "POST", "/api/v1/events/:event_id/scans" ]
  ].freeze

  api_routes = Rails.application.routes.routes.filter_map do |route|
    path = route.path.spec.to_s.delete_suffix("(.:format)")
    next unless path.start_with?("/api/")

    route.verb.split("|").map { |verb| [ verb, path ] }
  end.flatten(1).uniq

  let(:event) { create(:event) }
  let(:reader) { create(:reader, event: event) }
  let(:token) { reader.issue_token! }

  # Every id in a path is the reader's own event's: the most a leaked token
  # could plausibly name, and what its three endpoints accept.
  def request_status(verb, path, bearer)
    url = path.gsub(/:\w+/, event.id)
    process verb.downcase.to_sym, url, params: {}, headers: { "Authorization" => "Bearer #{bearer}" }, as: :json
    response.status
  end

  it "finds the API's routes to walk" do
    expect(api_routes.size).to be > 100
    expect(api_routes).to include(*ALLOWED)
  end

  (api_routes - ALLOWED).each do |verb, path|
    it "is no use on #{verb} #{path}" do
      made_up = request_status(verb, path, "attn_rdr_#{SecureRandom.urlsafe_base64(32)}")
      with_reader = request_status(verb, path, token)

      # Refused as a reader, or an endpoint that never looks at the bearer
      # token and so treats it as it would no token at all.
      expect(with_reader).to satisfy("be 401, 403 or what a made-up token gets (#{made_up})") { |status|
        [ 401, 403 ].include?(status) || status == made_up
      }
      expect(response.parsed_body).to eq("error" => "A reader token can't be used for this") if with_reader == 403 && made_up == 401
    end
  end

  ALLOWED.each do |verb, path|
    it "is accepted on #{verb} #{path}" do
      expect(request_status(verb, path, token)).not_to be_in([ 401, 403 ])
    end
  end

  it "is refused on its own endpoints for any event but its own" do
    other = create(:event)

    get "/api/v1/events/#{other.id}/checkin_codes", headers: { "Authorization" => "Bearer #{token}" }
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/events/#{other.id}/scans", params: { participant_id: SecureRandom.uuid },
      headers: { "Authorization" => "Bearer #{token}" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "is not mistaken for any other kind of token" do
    expect(MobileToken.find_by_token(token)).to be_nil
    expect(GlobalApiToken.find_by_token(token)).to be_nil
    expect(EventApiToken.find_by_token(token)).to be_nil
    expect(SeriesApiToken.find_by_token(token)).to be_nil
  end
end
