require "rails_helper"

# What a check-in reader's own token can do with scans and ticket keys, and
# what it gets back.
RSpec.describe "A reader's scans", type: :request, fiat_registrations: true do
  let(:event) { create(:event) }
  let(:operator) { create(:user, name: "Olive Operator", global_role: "global_admin") }
  let(:reader) { create(:reader, event: event, name: "Door 1", operator: operator) }
  let(:token) { reader.issue_token! }
  let(:headers) { { "Authorization" => "Bearer #{token}", "X-Attend-Scanner" => "2" } }
  let(:scan_context) { event.scan_contexts.find_by!(checks_in: true) }
  let(:participant) do
    create(:participant, legal_first_name: "Robin", legal_last_name: "Hartley", email: "robin.hartley@example.com", phone: "+14155550132")
  end
  let(:participant_event) { create(:participant_event, event: event, participant: participant) }

  def scan(event_id: event.id, **params)
    post "/api/v1/events/#{event_id}/scans",
      params: { participant_id: participant_event.id, scan_context_id: scan_context.id, client_scan_id: SecureRandom.uuid }.merge(params),
      headers: headers, as: :json
  end

  describe "POST /api/v1/events/:event_id/scans" do
    it "records the scan under the reader and the staff member who answers for it" do
      expect { scan }.to change { participant_event.scans.count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(participant_event.scans.sole).to have_attributes(reader: reader, user: operator, scan_context: scan_context, source: "qr")
    end

    it "answers with only what the reader's screen shows" do
      scan

      body = response.parsed_body
      expect(body.keys).to contain_exactly("success", "outcome", "first_scan_in_context", "first_scanned_at", "deduplicated", "participant")
      expect(body).to include("success" => true, "outcome" => "scanned", "first_scan_in_context" => true, "deduplicated" => false)
      expect(body["participant"]).to eq(
        "participant_event_id" => participant_event.id,
        "display_name" => participant.display_name,
        "groups" => []
      )
    end

    it "gives away nothing else about the person, or about staff" do
      participant_event.create_medical!(allergies: "Peanuts", medical_conditions: "Asthma", has_anaphylaxis_risk: true)
      participant_event.create_safeguarding_info!(freedom_waiver_granted: true, high_support_flag: true)
      scan

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["participant"].keys).to contain_exactly("participant_event_id", "display_name", "groups")
      [
        participant.id, participant.email, "+14155550132", "Peanuts", "Asthma",
        operator.email, operator.name, "has_anaphylaxis_risk", "high_support_flag", "freedom_waiver",
        "nfc_badge_token", "scans_by_context", "scanned_by", "headshot"
      ].each do |secret|
        expect(response.body).not_to include(secret)
      end
    end

    it "returns the same trimmed answer for a retry" do
      id = SecureRandom.uuid
      scan(client_scan_id: id)
      expect { scan(client_scan_id: id) }.not_to change(Scan, :count)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("deduplicated" => true, "outcome" => "scanned")
      expect(response.parsed_body["participant"].keys).to contain_exactly("participant_event_id", "display_name", "groups")
    end

    it "accepts an NFC badge" do
      event.update!(nfc_badges_enabled: true)
      badge = participant_event.ensure_nfc_badge_token!
      participant_event.update!(nfc_badge_assigned_at: Time.current)

      scan(participant_id: nil, badge_token: badge)

      expect(response).to have_http_status(:ok)
      expect(participant_event.scans.sole).to have_attributes(source: "nfc", reader: reader)
    end

    it "never records a manual scan, whatever the reader claims" do
      scan(source: "manual")

      expect(participant_event.scans.sole.source).to eq("qr")
    end

    it "refuses another event" do
      elsewhere = create(:event)
      there = create(:participant_event, event: elsewhere)

      expect {
        scan(event_id: elsewhere.id, participant_id: there.id, scan_context_id: elsewhere.scan_contexts.first.id)
      }.not_to change(Scan, :count)

      expect(response).to have_http_status(:forbidden)
      expect(response.parsed_body.keys).to eq([ "error" ])
    end

    it "accepts any scan point of its own event, such as the one a queued scan was made at" do
      lunch = event.scan_contexts.create!(name: "Lunch", kind: "tracking_only")
      scan(scan_context_id: lunch.id)

      expect(response).to have_http_status(:ok)
      expect(participant_event.scans.sole.scan_context).to eq(lunch)
    end

    it "uses the reader's own scan point when the scan names none" do
      lunch = event.scan_contexts.create!(name: "Lunch", kind: "tracking_only")
      reader.update!(scan_context: lunch)
      scan(scan_context_id: nil)

      expect(response).to have_http_status(:ok)
      expect(participant_event.scans.sole.scan_context).to eq(lunch)
    end

    it "refuses a scan point of another event" do
      scan(scan_context_id: create(:event).scan_contexts.first.id)

      expect(response).to have_http_status(:unprocessable_content)
      expect(Scan.count).to eq(0)
    end

    it "is not turned away as an out-of-date mobile scanner" do
      allow(CheckinCode).to receive(:signing_enabled?).and_return(true)
      post "/api/v1/events/#{event.id}/scans",
        params: { participant_id: participant_event.id, scan_context_id: scan_context.id },
        headers: headers.except("X-Attend-Scanner"), as: :json

      expect(response).to have_http_status(:ok)
    end

    describe "groups" do
      before do
        event.update!(groups_enabled: true)
        group = create(:group, event: event, name: "Red Pandas", color: "#ec3750")
        create(:group_membership, group: group, participant_event: participant_event)
      end

      it "sends each group's name and colour, and nothing else about it" do
        scan

        expect(response.parsed_body.dig("participant", "groups")).to eq([ { "name" => "Red Pandas", "color" => "#ec3750" } ])
      end

      it "sends none when the reader's show_group setting is off" do
        reader.update_by(operator, settings: { show_group: false })
        scan

        expect(response.parsed_body.dig("participant", "groups")).to eq([])
      end

      it "sends none when the event doesn't use groups" do
        event.update!(groups_enabled: false)
        scan

        expect(response.parsed_body.dig("participant", "groups")).to eq([])
      end
    end

    describe "the freedom waiver" do
      before do
        event.update!(freedom_waivers_enabled: true)
        participant_event.create_safeguarding_info!(freedom_waiver_granted: true)
      end

      it "is left out unless the reader is set to show it" do
        scan

        expect(response.parsed_body["participant"]).not_to have_key("freedom_waiver_granted")
      end

      it "is sent when the reader is set to show it" do
        reader.update_by(operator, settings: { show_freedom_waiver: true })
        scan

        expect(response.parsed_body["participant"]).to include("freedom_waiver_granted" => true)
      end

      it "is false, not missing, for someone without one" do
        reader.update_by(operator, settings: { show_freedom_waiver: true })
        participant_event.safeguarding_info.update!(freedom_waiver_granted: false)
        scan

        expect(response.parsed_body["participant"]).to include("freedom_waiver_granted" => false)
      end

      it "is left out when the event doesn't use freedom waivers, whatever the setting" do
        reader.update_by(operator, settings: { show_freedom_waiver: true })
        event.update!(freedom_waivers_enabled: false)
        scan

        expect(response.parsed_body["participant"]).not_to have_key("freedom_waiver_granted")
      end
    end

    describe "when the staff member who answers for it loses access" do
      let(:operator) { create(:user, name: "Olive Operator") }
      let!(:assignment) { create(:event_role_assignment, user: operator, event: event, role: "ops") }

      it "scans while they can change the event" do
        scan

        expect(response).to have_http_status(:ok)
      end

      it "is refused, without the 401 that would make it forget its token" do
        token
        assignment.destroy!

        expect { scan }.not_to change(Scan, :count)

        expect(response).to have_http_status(:forbidden)
        expect(response.parsed_body["error"]).to include("no longer has access")
        expect(response.body).not_to include("Olive", operator.email)
      end

      it "is refused when they were made read-only" do
        token
        assignment.update!(role: "read_only")

        scan

        expect(response).to have_http_status(:forbidden)
      end

      it "is refused when their account is gone" do
        token
        reader.update!(operator: nil)

        scan

        expect(response).to have_http_status(:forbidden)
      end

      it "scans again once another staff member takes it over" do
        token
        assignment.destroy!
        successor = create(:user, global_role: "global_admin")
        reader.update_by(successor, take_over: true)

        scan

        expect(response).to have_http_status(:ok)
        expect(participant_event.scans.sole).to have_attributes(user: successor, reader: reader)
      end
    end

    it "is cut off the moment it is unpaired" do
      scan
      expect(response).to have_http_status(:ok)

      reader.revoke!(by: operator)

      expect { scan }.not_to change(Scan, :count)
      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "GET /api/v1/events/:event_id/checkin_codes" do
    it "gives the reader its own event's ticket keys" do
      get "/api/v1/events/#{event.id}/checkin_codes", headers: headers

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.keys).to contain_exactly("signing", "keys", "cancelled")
    end

    it "refuses another event" do
      get "/api/v1/events/#{create(:event).id}/checkin_codes", headers: headers

      expect(response).to have_http_status(:forbidden)
    end

    it "refuses a suspended reader" do
      token
      reader.update!(operator: nil)

      get "/api/v1/events/#{event.id}/checkin_codes", headers: headers

      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET /api/v1/events/:event_id/scans, for staff" do
    let(:staff_headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(operator).token}" } }

    it "says which reader made each scan, and null for one a person made" do
      scan
      by_hand = create(:participant_event, event: event)
      post "/api/v1/events/#{event.id}/scans",
        params: { participant_id: by_hand.id, scan_context_id: scan_context.id },
        headers: staff_headers.merge("X-Attend-Scanner" => "2"), as: :json
      expect(response.parsed_body.dig("scan", "reader")).to be_nil

      get "/api/v1/events/#{event.id}/scans", headers: staff_headers

      scans = response.parsed_body["scans"].index_by { |s| s["participant_event_id"] }
      expect(scans[participant_event.id]["reader"]).to eq("id" => reader.id, "name" => "Door 1")
      expect(scans[participant_event.id]["scanned_by"]).to eq("Olive Operator")
      expect(scans[by_hand.id]["reader"]).to be_nil
    end

    it "still names a reader that has since been unpaired" do
      scan
      reader.revoke!(by: operator)

      get "/api/v1/events/#{event.id}/scans", headers: staff_headers

      expect(response.parsed_body["scans"].sole["reader"]).to eq("id" => reader.id, "name" => "Door 1")
    end

    it "is closed to the reader itself" do
      get "/api/v1/events/#{event.id}/scans", headers: headers

      expect(response).to have_http_status(:forbidden)
    end
  end
end
