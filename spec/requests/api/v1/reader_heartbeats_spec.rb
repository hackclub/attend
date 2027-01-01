require "rails_helper"

RSpec.describe "Api::V1::ReaderHeartbeats", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, name: "Campfire Flagship") }
  let(:reader) { create(:reader, event: event, name: "Door 1") }
  let(:token) { reader.issue_token! }

  def heartbeat(bearer = token, **params)
    post "/api/v1/reader/heartbeat", params: params, headers: { "Authorization" => "Bearer #{bearer}" }, as: :json
  end

  it "records what the reader reports and answers with its configuration" do
    reader.update_by(reader.operator, settings: { brightness: 6000, beep: true, offline: "queue", result_seconds: 2.5 })

    freeze_time do
      heartbeat(firmware_version: "1.2.0", queued_scans: 3, nfc: "ready", uptime_seconds: 5400)

      expect(response).to have_http_status(:ok)
      expect(reader.reload).to have_attributes(
        last_seen_at: Time.current, firmware_version: "1.2.0", queued_scans: 3, nfc_state: "ready", uptime_seconds: 5400
      )
    end

    body = response.parsed_body
    expect(body.keys).to contain_exactly("reader", "interval")
    expect(body["interval"]).to eq(15)
    expect(body["reader"]).to eq(
      "id" => reader.id,
      "name" => "Door 1",
      "event" => { "id" => event.id, "name" => "Campfire Flagship", "slug" => event.slug, "timezone" => event.timezone_identifier },
      "scan_context" => { "id" => reader.scan_context.id, "name" => reader.scan_context.name, "checks_in" => true },
      "settings" => {
        "brightness" => 6000, "beep" => true, "offline" => "queue", "result_seconds" => 2.5,
        "show_group" => event.groups_enabled?, "show_freedom_waiver" => false
      },
      "status" => "active",
      "status_message" => nil
    )
  end

  it "leaves out the settings staff haven't set, so the device keeps its defaults" do
    heartbeat

    expect(response.parsed_body.dig("reader", "settings").keys).to contain_exactly("show_group", "show_freedom_waiver")
  end

  it "sends a null scan point once the reader's was deleted" do
    other = event.scan_contexts.create!(name: "Lunch", kind: "tracking_only")
    reader.update!(scan_context: other)
    other.destroy!

    heartbeat

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["reader"]).to include("scan_context" => nil)
  end

  it "tells the reader of a change at its next heartbeat" do
    heartbeat
    lunch = event.scan_contexts.create!(name: "Lunch", kind: "tracking_only")
    reader.update_by(reader.operator, name: "Lunch line", scan_context_id: lunch.id)

    heartbeat

    expect(response.parsed_body["reader"]).to include("name" => "Lunch line")
    expect(response.parsed_body.dig("reader", "scan_context")).to eq("id" => lunch.id, "name" => "Lunch", "checks_in" => false)
  end

  it "ignores a report it can't make sense of rather than failing the heartbeat" do
    heartbeat(queued_scans: "lots", nfc: "on fire", uptime_seconds: -4, firmware_version: "v" * 300)

    expect(response).to have_http_status(:ok)
    expect(reader.reload).to have_attributes(queued_scans: nil, nfc_state: nil, uptime_seconds: nil)
    expect(reader.firmware_version.length).to eq(Reader::REPORTED_STRING_LIMIT)
  end

  it "answers 401 for a token it doesn't know" do
    heartbeat("attn_rdr_#{SecureRandom.urlsafe_base64(32)}")

    expect(response).to have_http_status(:unauthorized)
    expect(response.parsed_body.keys).to eq([ "error" ])
  end

  it "answers 401 from the moment the reader is unpaired" do
    heartbeat
    expect(response).to have_http_status(:ok)

    reader.revoke!(by: reader.operator)
    heartbeat

    expect(response).to have_http_status(:unauthorized)
  end

  it "answers 401 for the old token once a new one was issued" do
    old = token
    reader.issue_token!

    heartbeat(old)

    expect(response).to have_http_status(:unauthorized)
  end

  # A passing failure must not make the reader forget its token.
  it "keeps answering a suspended reader, and says it is suspended" do
    operator = create(:user)
    assignment = create(:event_role_assignment, user: operator, event: event, role: "ops")
    reader.update!(operator: operator)
    assignment.destroy!

    heartbeat

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["reader"]).to include("status" => "suspended")
    expect(response.parsed_body.dig("reader", "status_message")).to include("no longer has access to Campfire Flagship")
    # On a public screen: nobody is named.
    expect(response.body).not_to include(operator.email, operator.name)
  end

  it "is not for people or API keys" do
    admin = create(:user, global_role: "global_admin")

    heartbeat(MobileToken.generate_for(admin).token)
    expect(response).to have_http_status(:forbidden)

    heartbeat(EventApiToken.generate_for(event, user: admin, name: "integration").token)
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/reader/heartbeat"
    expect(response).to have_http_status(:unauthorized)
  end
end
