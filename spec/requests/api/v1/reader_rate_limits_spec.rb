require "rails_helper"

# Rack::Attack is off in the test environment, so turn it on by hand (see
# health_check_rack_attack_spec.rb).
#
# A venue's readers all call from one address, so a paired reader is counted
# on its own (by the reader behind its token) and not against the address.
RSpec.describe "Check-in reader rate limits", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event) }

  before do
    @original_store = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    Rack::Attack.enabled = true
    freeze_time
  end

  after do
    Rack::Attack.enabled = false
    Rack::Attack.cache.store = @original_store
  end

  def paired_reader
    reader = create(:reader, event: event)
    [ reader, { "Authorization" => "Bearer #{reader.issue_token!}" } ]
  end

  def heartbeat(headers)
    post "/api/v1/reader/heartbeat", params: { queued_scans: 0, nfc: "ready" }, headers: headers, as: :json
    response.status
  end

  # Nobody by that id, so a 404: refused by the app, not by the limit.
  def scan(headers)
    post "/api/v1/events/#{event.id}/scans", params: { participant_id: SecureRandom.uuid }, headers: headers, as: :json
    response.status
  end

  it "lets a venue's twenty readers report in from one address, and leaves that address its own allowance" do
    readers = Array.new(20) { paired_reader.last }

    # 320 heartbeats: more than the 300 an address gets in five minutes.
    statuses = Array.new(16) { readers.map { |headers| heartbeat(headers) } }.flatten
    expect(statuses.uniq).to eq([ 200 ])

    get "/api/v1/me"
    expect(response).to have_http_status(:unauthorized)
  end

  it "lets one reader send a queue of 300 scans at once, then holds it for the rest of the minute" do
    _, headers = paired_reader
    _, neighbour = paired_reader

    statuses = Array.new(300) { scan(headers) }
    expect(statuses.uniq).to eq([ 404 ])
    expect(scan(headers)).to eq(429)

    # Only that reader, and only its scans.
    expect(scan(neighbour)).to eq(404)
    expect(heartbeat(headers)).to eq(200)

    travel 1.minute
    expect(scan(headers)).to eq(404)
  end

  it "holds a reader to 60 other requests a minute without touching its scans" do
    _, headers = paired_reader

    statuses = Array.new(60) { heartbeat(headers) }
    expect(statuses.uniq).to eq([ 200 ])
    expect(heartbeat(headers)).to eq(429)

    get "/api/v1/events/#{event.id}/checkin_codes", headers: headers
    expect(response).to have_http_status(:too_many_requests)

    expect(scan(headers)).to eq(404)
  end

  it "gives a made-up or unpaired reader token no bucket of its own: it is counted by address" do
    reader, unpaired = paired_reader
    reader.revoke!

    statuses = Array.new(299) { heartbeat("Authorization" => "Bearer #{Reader::TOKEN_PREFIX}#{SecureRandom.urlsafe_base64(32)}") }
    statuses << heartbeat(unpaired)
    expect(statuses.uniq).to eq([ 401 ])

    expect(heartbeat("Authorization" => "Bearer #{Reader::TOKEN_PREFIX}another")).to eq(429)
    expect(scan(unpaired)).to eq(429)
  end

  it "counts readers waiting to be paired by address, apart from everything else" do
    # 301 polls: past the address's general allowance, inside the polling one.
    statuses = Array.new(301) do
      post "/api/v1/reader_pairings/poll", params: { device_code: SecureRandom.urlsafe_base64(32) }, as: :json
      response.status
    end
    expect(statuses.uniq).to eq([ 410 ])

    get "/api/v1/me"
    expect(response).to have_http_status(:unauthorized)
  end

  it "lets one address look up twenty pairing codes a minute, so a code can't be guessed" do
    statuses = Array.new(21) do
      get "/api/v1/reader_pairings/ACDE-FGHJ", headers: { "Authorization" => "Bearer nobody" }
      response.status
    end

    expect(statuses).to eq([ 401 ] * 20 + [ 429 ])

    get "/readers/pair", params: { code: "ACDE-FGHJ" }
    expect(response).to have_http_status(:too_many_requests)
  end

  it "counts refusing a pairing code with looking one up" do
    statuses = Array.new(21) do
      post "/api/v1/reader_pairings/ACDE-FGHJ/deny", headers: { "Authorization" => "Bearer nobody" }
      response.status
    end

    expect(statuses).to eq([ 401 ] * 20 + [ 429 ])

    get "/api/v1/reader_pairings/ACDE-FGHJ", headers: { "Authorization" => "Bearer nobody" }
    expect(response).to have_http_status(:too_many_requests)
  end

  it "lets one address start ten pairings a minute" do
    statuses = Array.new(11) do
      post "/api/v1/reader_pairings", params: { hardware: "proxmobil3" }, as: :json
      response.status
    end

    expect(statuses).to eq([ 201 ] * 10 + [ 429 ])
  end
end
