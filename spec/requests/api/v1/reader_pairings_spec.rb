require "rails_helper"

# The device's side of pairing: start one, poll it, collect the token once.
RSpec.describe "Api::V1::ReaderPairings", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event) }
  let(:staff) { create(:user, global_role: "global_admin") }

  def start_pairing(**params)
    post "/api/v1/reader_pairings",
      params: { hardware: "proxmobil3", serial: "pm3-0a1b2c", firmware_version: "1.2.0" }.merge(params), as: :json
    response.parsed_body
  end

  def poll(device_code)
    post "/api/v1/reader_pairings/poll", params: { device_code: device_code }, as: :json
  end

  def approve(user_code, name: "Door 1")
    ReaderPairing.find_by_user_code(user_code).approve!(user: staff, event: event, name: name,
      scan_context_id: event.scan_contexts.find_by!(checks_in: true).id)
  end

  describe "POST /api/v1/reader_pairings" do
    it "hands an unauthenticated reader a secret, a short code and a URL to show" do
      body = start_pairing

      expect(response).to have_http_status(:created)
      expect(body.keys).to contain_exactly("device_code", "user_code", "verification_url", "expires_in", "interval")
      expect(body["device_code"].length).to be >= 32
      expect(body["user_code"]).to match(/\A[ACDEFGHJKMNPQRTWXY234679]{4}-[ACDEFGHJKMNPQRTWXY234679]{4}\z/)
      expect(body["verification_url"]).to eq("http://www.example.com/readers/pair?code=#{body['user_code']}")
      expect(body["expires_in"]).to be_between(890, 900)
      expect(body["interval"]).to eq(3)
      expect(response.headers["Cache-Control"]).to eq("no-store")
    end

    it "stores a digest of the secret, never the secret" do
      body = start_pairing
      pairing = ReaderPairing.sole

      expect(pairing.device_code_digest).to eq(Digest::SHA256.hexdigest(body["device_code"]))
      expect(pairing.attributes.values.map(&:to_s)).not_to include(body["device_code"])
      expect(pairing).to have_attributes(hardware: "proxmobil3", serial: "pm3-0a1b2c", firmware_version: "1.2.0")
    end

    it "takes whatever the device says about itself without trusting its size or shape" do
      start_pairing(hardware: "x" * 500, serial: { nested: "thing" }, firmware_version: nil)

      expect(response).to have_http_status(:created)
      expect(ReaderPairing.sole.hardware.length).to eq(Reader::REPORTED_STRING_LIMIT)
      expect(ReaderPairing.sole.firmware_version).to be_nil
    end

    it "needs no body at all" do
      post "/api/v1/reader_pairings"

      expect(response).to have_http_status(:created)
    end
  end

  describe "POST /api/v1/reader_pairings/poll" do
    it "says pending until a staff member approves" do
      body = start_pairing
      poll(body["device_code"])

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("status" => "pending")
    end

    it "hands over the token and the reader's configuration once approved" do
      body = start_pairing
      reader = approve(body["user_code"])
      poll(body["device_code"])

      expect(response).to have_http_status(:ok)
      paired = response.parsed_body
      expect(paired["status"]).to eq("paired")
      expect(paired["token"]).to start_with("attn_rdr_")
      expect(paired["reader"]).to include(
        "id" => reader.id,
        "name" => "Door 1",
        "event" => { "id" => event.id, "name" => event.name, "slug" => event.slug, "timezone" => event.timezone_identifier },
        "scan_context" => { "id" => reader.scan_context_id, "name" => reader.scan_context.name, "checks_in" => true }
      )
      expect(paired["interval"]).to eq(15)
      expect(response.headers["Cache-Control"]).to eq("no-store")

      # The token works, and only its digest was kept.
      expect(Reader.find_by_token(paired["token"])).to eq(reader)
      expect(reader.reload.token_digest).to eq(Digest::SHA256.hexdigest(paired["token"]))
      expect(reader.attributes.values.map(&:to_s)).not_to include(paired["token"])
    end

    it "returns the token once: a second poll is gone" do
      body = start_pairing
      approve(body["user_code"])
      poll(body["device_code"])
      token = response.parsed_body["token"]

      travel 5.seconds
      poll(body["device_code"])

      expect(response).to have_http_status(:gone)
      expect(response.parsed_body.keys).to eq([ "error" ])
      expect(response.body).not_to include(token)
    end

    it "is gone once the pairing has expired" do
      body = start_pairing

      travel 16.minutes
      poll(body["device_code"])

      expect(response).to have_http_status(:gone)
      expect(response.parsed_body["error"]).to be_present
    end

    it "is gone once a staff member has refused it" do
      body = start_pairing
      ReaderPairing.find_by_user_code(body["user_code"]).deny!
      poll(body["device_code"])

      expect(response).to have_http_status(:gone)
    end

    it "is gone when the reader was unpaired before it collected its token" do
      body = start_pairing
      approve(body["user_code"]).revoke!(by: staff)
      poll(body["device_code"])

      expect(response).to have_http_status(:gone)
    end

    it "is gone for a secret it has never seen" do
      poll("not-a-device-code")

      expect(response).to have_http_status(:gone)
    end

    it "asks for the secret" do
      post "/api/v1/reader_pairings/poll", params: {}, as: :json

      expect(response).to have_http_status(:bad_request)
    end

    it "still hands over a token approved in the pairing's last seconds" do
      body = start_pairing
      travel 14.minutes + 55.seconds
      approve(body["user_code"])
      travel 30.seconds
      poll(body["device_code"])

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["status"]).to eq("paired")
    end

    it "refuses a reader polling faster than it was told to, and says when to come back" do
      body = start_pairing
      poll(body["device_code"])
      poll(body["device_code"])

      expect(response).to have_http_status(:too_many_requests)
      expect(response.headers["Retry-After"]).to eq("3")
      expect(response.parsed_body["error"]).to be_present

      travel 3.seconds
      poll(body["device_code"])
      expect(response).to have_http_status(:ok)
    end

    it "does not hand the token to a poll that came too fast" do
      body = start_pairing
      poll(body["device_code"])
      approve(body["user_code"])
      poll(body["device_code"])

      expect(response).to have_http_status(:too_many_requests)
      expect(response.body).not_to include("attn_rdr_")

      travel 3.seconds
      poll(body["device_code"])
      expect(response.parsed_body["status"]).to eq("paired")
    end
  end

  describe "GET /api/v1/reader_pairings/:user_code" do
    let(:headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(staff).token}" } }

    it "tells a staff member which reader is asking" do
      body = start_pairing
      get "/api/v1/reader_pairings/#{body['user_code'].downcase.delete('-')}", headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["pairing"]).to include(
        "user_code" => body["user_code"], "hardware" => "proxmobil3", "serial" => "pm3-0a1b2c", "firmware_version" => "1.2.0"
      )
      expect(response.body).not_to include(body["device_code"])
    end

    it "is not found for a code nobody is waiting with" do
      body = start_pairing
      ReaderPairing.sole.deny!

      get "/api/v1/reader_pairings/#{body['user_code']}", headers: headers
      expect(response).to have_http_status(:not_found)

      get "/api/v1/reader_pairings/AAAA-AAAA", headers: headers
      expect(response).to have_http_status(:not_found)
    end

    it "is closed to someone who couldn't approve a pairing anywhere" do
      body = start_pairing
      participant = create(:user)
      read_only = create(:user)
      create(:event_role_assignment, user: read_only, event: event, role: "read_only")

      [ participant, read_only ].each do |user|
        get "/api/v1/reader_pairings/#{body['user_code']}",
          headers: { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }
        expect(response).to have_http_status(:forbidden)
      end

      get "/api/v1/reader_pairings/#{body['user_code']}"
      expect(response).to have_http_status(:unauthorized)
    end

    describe "a serial that is already paired" do
      let(:ops) { create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: "ops") } }
      let(:ops_headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(ops).token}" } }

      def already_paired(headers)
        body = start_pairing
        get "/api/v1/reader_pairings/#{body['user_code']}", headers: headers
        response.parsed_body.dig("pairing", "already_paired")
      end

      it "is an empty list when nothing is paired with it" do
        create(:reader, event: event, hardware: "proxmobil3", serial: "pm3-ffffff")

        expect(already_paired(ops_headers)).to eq([])
      end

      it "names the reader paired with the same hardware and serial, and its event" do
        reader = create(:reader, event: event, name: "Door 1", hardware: "proxmobil3", serial: "pm3-0a1b2c")
        create(:reader, event: event, hardware: "another-kind", serial: "pm3-0a1b2c")
        create(:reader, event: event, hardware: "proxmobil3", serial: "pm3-0a1b2c").revoke!

        expect(already_paired(ops_headers)).to eq([
          { "id" => reader.id, "name" => "Door 1", "event_id" => event.id, "event_name" => event.name }
        ])
      end

      it "says nothing of an event the caller can't open" do
        elsewhere = create(:reader, name: "Their door", hardware: "proxmobil3", serial: "pm3-0a1b2c")

        expect(already_paired(ops_headers)).to eq([])
        expect(response.body).not_to include("Their door", elsewhere.event.name, elsewhere.event_id)

        # A global admin can open every event.
        expect(already_paired(headers).map { |reader| reader["id"] }).to eq([ elsewhere.id ])
      end

      it "covers an event the caller can only read" do
        other_event = create(:event)
        create(:event_role_assignment, user: ops, event: other_event, role: "read_only")
        reader = create(:reader, event: other_event, hardware: "proxmobil3", serial: "pm3-0a1b2c")

        expect(already_paired(ops_headers).map { |r| r["id"] }).to eq([ reader.id ])
      end

      it "matches nothing for a reader that gave no serial" do
        create(:reader, event: event, hardware: "proxmobil3", serial: nil)
        body = start_pairing(serial: nil)

        get "/api/v1/reader_pairings/#{body['user_code']}", headers: headers
        expect(response.parsed_body.dig("pairing", "already_paired")).to eq([])
      end
    end
  end

  describe "POST /api/v1/reader_pairings/:user_code/deny" do
    let(:headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(staff).token}" } }

    it "refuses the pairing, so the reader starts over and the code stops working" do
      body = start_pairing

      post "/api/v1/reader_pairings/#{body['user_code'].downcase.delete('-')}/deny", headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to eq("success" => true)
      expect(ReaderPairing.sole).to be_denied

      poll(body["device_code"])
      expect(response).to have_http_status(:gone)

      get "/api/v1/reader_pairings/#{body['user_code']}", headers: headers
      expect(response).to have_http_status(:not_found)

      post "/api/v1/events/#{event.id}/readers", params: { user_code: body["user_code"], name: "Door 1" }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)
      expect(Reader.count).to eq(0)
    end

    it "is not found for a code nobody is waiting with, and leaves an approved reader alone" do
      body = start_pairing
      reader = approve(body["user_code"])

      post "/api/v1/reader_pairings/#{body['user_code']}/deny", headers: headers
      expect(response).to have_http_status(:not_found)
      expect(ReaderPairing.sole).not_to be_denied
      expect(reader.reload).to be_active

      post "/api/v1/reader_pairings/AAAA-AAAA/deny", headers: headers
      expect(response).to have_http_status(:not_found)

      expired = start_pairing
      travel ReaderPairing::EXPIRES_IN + 1.second
      post "/api/v1/reader_pairings/#{expired['user_code']}/deny", headers: headers
      expect(response).to have_http_status(:not_found)
    end

    it "is closed to someone who couldn't approve a pairing anywhere" do
      body = start_pairing
      read_only = create(:user)
      create(:event_role_assignment, user: read_only, event: event, role: "read_only")

      [ create(:user), read_only ].each do |user|
        post "/api/v1/reader_pairings/#{body['user_code']}/deny",
          headers: { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }
        expect(response).to have_http_status(:forbidden)
      end

      post "/api/v1/reader_pairings/#{body['user_code']}/deny"
      expect(response).to have_http_status(:unauthorized)

      expect(ReaderPairing.sole).to be_pending
    end

    it "is open to anyone who can change an event" do
      body = start_pairing
      ops = create(:user)
      create(:event_role_assignment, user: ops, event: event, role: "ops")

      post "/api/v1/reader_pairings/#{body['user_code']}/deny",
        headers: { "Authorization" => "Bearer #{MobileToken.generate_for(ops).token}" }

      expect(response).to have_http_status(:ok)
      expect(ReaderPairing.sole).to be_denied
    end
  end
end
