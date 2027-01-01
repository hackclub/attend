require "rails_helper"

# The staff side: what the mobile app's reader monitor calls.
RSpec.describe "Api::V1::Readers", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event) }
  let(:admin) { create(:user, name: "Ada Admin", global_role: "global_admin") }
  let(:ops) { create(:user, name: "Opal Ops").tap { |user| create(:event_role_assignment, user: user, event: event, role: "ops") } }
  let(:check_in) { event.scan_contexts.find_by!(checks_in: true) }

  def headers_for(user)
    { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }
  end

  def pending_pairing
    ReaderPairing.start!(hardware: "proxmobil3", serial: "pm3-0a1b2c", firmware_version: "1.2.0")
  end

  describe "GET /api/v1/events/:event_id/readers" do
    it "lists the event's paired readers with what each last reported" do
      reader = create(:reader, event: event, name: "Door 1", operator: admin)
      reader.record_heartbeat!(firmware_version: "1.2.0", queued_scans: 3, nfc: "ready", uptime_seconds: 60)
      create(:reader, event: event, name: "Unpaired").revoke!(by: admin)
      create(:reader, name: "Elsewhere")

      get "/api/v1/events/#{event.id}/readers", headers: headers_for(admin)

      expect(response).to have_http_status(:ok)
      listed = response.parsed_body["readers"]
      expect(listed.map { |r| r["name"] }).to eq([ "Door 1" ])
      expect(listed.first).to include(
        "id" => reader.id,
        "event_id" => event.id,
        "scan_context" => { "id" => check_in.id, "name" => check_in.name, "checks_in" => true },
        "settings" => {},
        "hardware" => "proxmobil3",
        "firmware_version" => "1.2.0",
        "queued_scans" => 3,
        "nfc" => "ready",
        "online" => true,
        "status" => "active",
        "operator" => { "id" => admin.id, "name" => "Ada Admin" },
        "paired_by" => { "id" => admin.id, "name" => "Ada Admin" }
      )
      expect(listed.first["last_seen_at"]).to be_present
      expect(response.body).not_to include("token")
    end

    it "shows a reader that has gone quiet as offline" do
      reader = create(:reader, event: event)
      reader.record_heartbeat!
      travel 2.minutes

      get "/api/v1/events/#{event.id}/readers", headers: headers_for(admin)

      expect(response.parsed_body["readers"].first).to include("online" => false)
    end

    it "is open to read-only staff, and closed to everyone outside the event" do
      read_only = create(:user)
      create(:event_role_assignment, user: read_only, event: event, role: "read_only")

      get "/api/v1/events/#{event.id}/readers", headers: headers_for(read_only)
      expect(response).to have_http_status(:ok)

      get "/api/v1/events/#{event.id}/readers", headers: headers_for(create(:user))
      expect(response).to have_http_status(:forbidden)

      key = EventApiToken.generate_for(event, user: admin, name: "integration").token
      get "/api/v1/events/#{event.id}/readers", headers: { "Authorization" => "Bearer #{key}" }
      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET /api/v1/events/:event_id/readers/:id" do
    let!(:reader) { create(:reader, event: event, name: "Door 1", operator: admin) }

    it "returns one reader, as the list does" do
      reader.record_heartbeat!(firmware_version: "1.2.0", queued_scans: 2, nfc: "ready", uptime_seconds: 60)

      get "/api/v1/events/#{event.id}/readers/#{reader.id}", headers: headers_for(admin)
      expect(response).to have_http_status(:ok)
      shown = response.parsed_body["reader"]

      get "/api/v1/events/#{event.id}/readers", headers: headers_for(admin)
      expect(shown).to eq(response.parsed_body["readers"].sole)
      expect(shown).to include("id" => reader.id, "name" => "Door 1", "queued_scans" => 2, "online" => true)
      expect(shown.to_json).not_to include("token")
    end

    it "is open to read-only staff, and closed to everyone outside the event" do
      read_only = create(:user)
      create(:event_role_assignment, user: read_only, event: event, role: "read_only")

      get "/api/v1/events/#{event.id}/readers/#{reader.id}", headers: headers_for(read_only)
      expect(response).to have_http_status(:ok)

      get "/api/v1/events/#{event.id}/readers/#{reader.id}", headers: headers_for(create(:user))
      expect(response).to have_http_status(:forbidden)

      key = EventApiToken.generate_for(event, user: admin, name: "integration").token
      get "/api/v1/events/#{event.id}/readers/#{reader.id}", headers: { "Authorization" => "Bearer #{key}" }
      expect(response).to have_http_status(:forbidden)
    end

    it "can't reach another event's reader, or an unpaired one" do
      get "/api/v1/events/#{event.id}/readers/#{create(:reader).id}", headers: headers_for(admin)
      expect(response).to have_http_status(:not_found)

      reader.revoke!(by: admin)
      get "/api/v1/events/#{event.id}/readers/#{reader.id}", headers: headers_for(admin)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /api/v1/events/:event_id/readers" do
    it "approves the pairing a reader is showing the code for" do
      pairing = pending_pairing

      expect {
        post "/api/v1/events/#{event.id}/readers",
          params: { user_code: pairing.formatted_user_code.downcase, name: " Door 1 ", scan_context_id: check_in.id, settings: { brightness: 6000 } },
          headers: headers_for(ops), as: :json
      }.to change { event.readers.count }.by(1)

      expect(response).to have_http_status(:created)
      reader = event.readers.sole
      expect(reader).to have_attributes(
        name: "Door 1", scan_context: check_in, paired_by: ops, operator: ops,
        hardware: "proxmobil3", serial: "pm3-0a1b2c", settings: { "brightness" => 6000 }, token_digest: nil
      )
      expect(response.parsed_body.dig("reader", "id")).to eq(reader.id)
      expect(response.body).not_to include("attn_rdr_", pairing.device_code)
      expect(pairing.reload).to be_approved

      log = AuditLog.find_by!(action: "pair_reader")
      expect(log).to have_attributes(record: reader, actor: ops, event: event)
    end

    it "uses the event's check-in point when none is named" do
      post "/api/v1/events/#{event.id}/readers", params: { user_code: pending_pairing.user_code, name: "Door 1" },
        headers: headers_for(admin), as: :json

      expect(event.readers.sole.scan_context).to eq(check_in)
    end

    it "refuses a code that is unknown, expired, refused or already used" do
      expired = pending_pairing.tap { |p| p.update!(expires_at: 1.minute.ago) }
      denied = pending_pairing.tap(&:deny!)
      used = pending_pairing.tap { |p| p.approve!(user: admin, event: event, name: "Door 1") }

      [ "AAAA-AAAA", expired.user_code, denied.user_code, used.user_code ].each do |code|
        expect {
          post "/api/v1/events/#{event.id}/readers", params: { user_code: code, name: "Door 2" }, headers: headers_for(admin), as: :json
        }.not_to change(Reader, :count)
        expect(response).to have_http_status(:not_found)
      end
    end

    it "leaves the pairing waiting when what was chosen can't be used" do
      pairing = pending_pairing

      post "/api/v1/events/#{event.id}/readers", params: { user_code: pairing.user_code, name: "" }, headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/events/#{event.id}/readers",
        params: { user_code: pairing.user_code, name: "Door 1", scan_context_id: create(:event).scan_contexts.first.id },
        headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)

      post "/api/v1/events/#{event.id}/readers",
        params: { user_code: pairing.user_code, name: "Door 1", settings: { brightness: 99_999, volume: 11 } },
        headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Brightness", "volume is not a reader setting")

      expect(Reader.count).to eq(0)
      expect(pairing.reload).to be_pending
    end

    it "takes write access to the event" do
      read_only = create(:user)
      create(:event_role_assignment, user: read_only, event: event, role: "read_only")
      outsider = create(:user).tap { |user| create(:event_role_assignment, user: user, event: create(:event), role: "event_admin") }
      pairing = pending_pairing

      [ read_only, outsider ].each do |user|
        post "/api/v1/events/#{event.id}/readers", params: { user_code: pairing.user_code, name: "Door 1" }, headers: headers_for(user), as: :json
        expect(response).to have_http_status(:forbidden)
      end
      expect(pairing.reload).to be_pending
    end

    describe "showing freedom waivers" do
      before { event.update!(freedom_waivers_enabled: true) }

      it "can't be switched on by ordinary staff" do
        pairing = pending_pairing
        post "/api/v1/events/#{event.id}/readers",
          params: { user_code: pairing.user_code, name: "Door 1", settings: { show_freedom_waiver: true } },
          headers: headers_for(ops), as: :json

        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body["error"]).to include("safeguarding lead")
        expect(Reader.count).to eq(0)
      end

      it "can be switched on by a safeguarding lead" do
        lead = create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: "safeguarding_lead") }
        post "/api/v1/events/#{event.id}/readers",
          params: { user_code: pending_pairing.user_code, name: "Door 1", settings: { show_freedom_waiver: true } },
          headers: headers_for(lead), as: :json

        expect(response).to have_http_status(:created)
        expect(event.readers.sole.settings).to eq("show_freedom_waiver" => true)
      end
    end
  end

  describe "PATCH /api/v1/events/:event_id/readers/:id" do
    let!(:reader) { create(:reader, event: event, name: "Door 1", operator: admin) }

    it "renames it, moves it to another scan point and changes its settings" do
      lunch = event.scan_contexts.create!(name: "Lunch", kind: "tracking_only")
      reader.update_by(admin, settings: { brightness: 6000, beep: true })

      patch "/api/v1/events/#{event.id}/readers/#{reader.id}",
        params: { name: "Lunch line", scan_context_id: lunch.id, settings: { beep: nil, offline: "reject", result_seconds: 4 } },
        headers: headers_for(ops), as: :json

      expect(response).to have_http_status(:ok)
      expect(reader.reload).to have_attributes(
        name: "Lunch line", scan_context: lunch,
        settings: { "brightness" => 6000, "offline" => "reject", "result_seconds" => 4.0 },
        operator: admin
      )
      expect(AuditLog.find_by!(action: "update", record: reader).actor).to eq(ops)
    end

    it "refuses values a reader couldn't use" do
      patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { settings: { offline: "explode" } },
        headers: headers_for(admin), as: :json

      expect(response).to have_http_status(:unprocessable_content)
      expect(reader.reload.settings).to eq({})
    end

    it "lets ordinary staff switch freedom waivers off but not on" do
      event.update!(freedom_waivers_enabled: true)
      reader.update_by(admin, settings: { show_freedom_waiver: true })

      # Unrelated changes leave it alone.
      patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { settings: { beep: true, show_freedom_waiver: true } },
        headers: headers_for(ops), as: :json
      expect(response).to have_http_status(:ok)
      expect(reader.reload.settings).to include("show_freedom_waiver" => true, "beep" => true)

      patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { settings: { show_freedom_waiver: false } },
        headers: headers_for(ops), as: :json
      expect(response).to have_http_status(:ok)

      patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { settings: { show_freedom_waiver: true } },
        headers: headers_for(ops), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(reader.reload.settings).to include("show_freedom_waiver" => false)
    end

    it "takes a reader over" do
      patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { take_over: true }, headers: headers_for(ops), as: :json

      expect(response).to have_http_status(:ok)
      expect(reader.reload).to have_attributes(operator: ops, paired_by: admin)
      expect(response.parsed_body.dig("reader", "operator")).to eq("id" => ops.id, "name" => "Opal Ops")
    end

    describe "moving it to another event" do
      let(:destination) { create(:event) }

      it "moves it for someone who can change both events, under their name" do
        event.update!(freedom_waivers_enabled: true)
        reader.update_by(admin, settings: { show_freedom_waiver: true, brightness: 500 })
        create(:event_role_assignment, user: ops, event: destination, role: "ops")

        patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { move_to_event_id: destination.id },
          headers: headers_for(ops), as: :json

        expect(response).to have_http_status(:ok)
        expect(reader.reload).to have_attributes(
          event: destination, operator: ops, scan_context: destination.scan_contexts.find_by!(checks_in: true)
        )
        # Not theirs to show at the new event.
        expect(reader.settings).to eq("show_freedom_waiver" => false, "brightness" => 500)
        expect(AuditLog.find_by!(action: "move", record: reader).metadata).to include("from_event_id" => event.id)
      end

      it "is refused for someone who can't change the destination" do
        patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { move_to_event_id: destination.id },
          headers: headers_for(ops), as: :json

        expect(response).to have_http_status(:forbidden)
        expect(reader.reload.event).to eq(event)
      end
    end

    it "can't reach another event's reader, or an unpaired one" do
      elsewhere = create(:reader)
      patch "/api/v1/events/#{event.id}/readers/#{elsewhere.id}", params: { name: "Mine now" }, headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:not_found)

      reader.revoke!(by: admin)
      patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { name: "Back" }, headers: headers_for(admin), as: :json
      expect(response).to have_http_status(:not_found)
    end

    it "takes write access to the event" do
      read_only = create(:user)
      create(:event_role_assignment, user: read_only, event: event, role: "read_only")

      patch "/api/v1/events/#{event.id}/readers/#{reader.id}", params: { name: "Nope" }, headers: headers_for(read_only), as: :json

      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "DELETE /api/v1/events/:event_id/readers/:id" do
    it "unpairs the reader, which cuts its token off at once" do
      reader = create(:reader, event: event, name: "Door 1")
      token = reader.issue_token!

      delete "/api/v1/events/#{event.id}/readers/#{reader.id}", headers: headers_for(ops)

      expect(response).to have_http_status(:ok)
      expect(reader.reload).to have_attributes(revoked?: true, revoked_by: ops)
      expect(AuditLog.find_by!(action: "unpair_reader", record: reader).actor).to eq(ops)

      post "/api/v1/reader/heartbeat", headers: { "Authorization" => "Bearer #{token}" }
      expect(response).to have_http_status(:unauthorized)
    end

    it "takes write access to the event" do
      reader = create(:reader, event: event)
      read_only = create(:user)
      create(:event_role_assignment, user: read_only, event: event, role: "read_only")

      delete "/api/v1/events/#{event.id}/readers/#{reader.id}", headers: headers_for(read_only)

      expect(response).to have_http_status(:forbidden)
      expect(reader.reload).not_to be_revoked
    end
  end
end
