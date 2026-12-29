require "rails_helper"

# The page the QR code on a check-in reader's screen opens.
RSpec.describe "Pairing a reader on the web", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, name: "Campfire Flagship", starts_at: 1.day.ago, ends_at: 1.day.from_now) }
  let(:check_in) { event.scan_contexts.find_by!(checks_in: true) }
  let(:staff) { create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: "ops") } }
  let(:pairing) { ReaderPairing.start!(hardware: "proxmobil3", serial: "pm3-0a1b2c", firmware_version: "1.2.0") }

  it "asks a signed-out visitor to sign in, and brings them back to the same code" do
    get pair_reader_path(code: pairing.formatted_user_code)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Continue with Hack Club")
    expect(response.body).not_to include("pm3-0a1b2c")
    expect(session["user_return_to"]).to eq(pair_reader_path(code: pairing.formatted_user_code))
  end

  context "signed in as staff" do
    before { sign_in staff }

    it "says which reader is asking, and to approve only one that is in front of you" do
      get pair_reader_path(code: pairing.formatted_user_code)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(
        pairing.formatted_user_code, "proxmobil3", "pm3-0a1b2c", "1.2.0",
        "Only approve a reader that is in front of you",
        "If someone sent you this link or this code, don", "Campfire Flagship", check_in.name
      )
      expect(response.body).not_to include(pairing.device_code)
    end

    it "finds the code however it was typed" do
      get pair_reader_path(code: " #{pairing.user_code.downcase} ")

      expect(response.body).to include("Pair this reader?")
    end

    it "offers a form to type the code when the link carries none" do
      get pair_reader_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Code on the reader")
    end

    it "says so when no reader is waiting with the code" do
      pairing.update!(expires_at: 1.minute.ago)

      get pair_reader_path(code: pairing.formatted_user_code)

      expect(response.body).to include("No reader is waiting with the code")
      expect(response.body).not_to include("pm3-0a1b2c")
    end

    it "pairs the reader to the chosen event and scan point under the approver's name" do
      lunch = event.scan_contexts.create!(name: "Lunch", kind: "tracking_only")

      expect {
        post pair_reader_path, params: { code: pairing.formatted_user_code, event_id: event.id, name: "Door 1", scan_context_id: lunch.id }
      }.to change { event.readers.count }.by(1)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Door 1 is paired", "recorded under your name")
      expect(response.body).not_to include("attn_rdr_")
      expect(event.readers.sole).to have_attributes(name: "Door 1", scan_context: lunch, paired_by: staff, operator: staff, serial: "pm3-0a1b2c")
      expect(AuditLog.find_by!(action: "pair_reader")).to have_attributes(actor: staff, event: event)

      # The reader's next poll collects its token.
      status, reader = pairing.reload.poll!
      expect(status).to eq(:paired)
      expect(Reader.find_by_token(reader.token)).to eq(event.readers.sole)
    end

    it "shows the form again when the name is missing" do
      post pair_reader_path, params: { code: pairing.formatted_user_code, event_id: event.id, name: "", scan_context_id: check_in.id }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("Pair this reader?", "Name can")
      expect(pairing.reload).to be_pending
    end

    it "won't pair to an event the person can't change" do
      read_only_event = create(:event)
      create(:event_role_assignment, user: staff, event: read_only_event, role: "read_only")

      [ read_only_event, create(:event) ].each do |other|
        post pair_reader_path, params: { code: pairing.formatted_user_code, event_id: other.id, name: "Door 1" }
        expect(response).not_to be_successful
      end
      expect(Reader.count).to eq(0)
      expect(pairing.reload).to be_pending
    end

    it "lists only events the person can change" do
      mine = create(:event, name: "Second Event Of Mine")
      create(:event_role_assignment, user: staff, event: mine, role: "event_admin")
      create(:event, name: "Somebody Else's Event")

      get pair_reader_path(code: pairing.formatted_user_code)

      expect(response.body).to include("Second Event Of Mine")
      expect(response.body).not_to include("Somebody Else")
    end

    it "refuses a pairing, so the reader is told to start again" do
      post deny_reader_pairing_path, params: { code: pairing.formatted_user_code }

      expect(response).to redirect_to(pair_reader_path)
      expect(pairing.reload).to be_denied
      expect(pairing.poll!).to eq(:gone)
    end

    it "can't approve the same code twice" do
      post pair_reader_path, params: { code: pairing.formatted_user_code, event_id: event.id, name: "Door 1", scan_context_id: check_in.id }
      post pair_reader_path, params: { code: pairing.formatted_user_code, event_id: event.id, name: "Door 2", scan_context_id: check_in.id }

      expect(response).to redirect_to(pair_reader_path(code: pairing.formatted_user_code))
      expect(event.readers.pluck(:name)).to eq([ "Door 1" ])
    end

    describe "showing freedom waivers" do
      before { event.update!(freedom_waivers_enabled: true) }

      it "isn't offered to ordinary staff, and is refused if they ask anyway" do
        get pair_reader_path(code: pairing.formatted_user_code)
        expect(response.body).not_to include("freedom waiver")

        post pair_reader_path, params: { code: pairing.formatted_user_code, event_id: event.id, name: "Door 1", scan_context_id: check_in.id, show_freedom_waiver: "1" }
        expect(response).to have_http_status(:unprocessable_content)
        expect(Reader.count).to eq(0)
      end

      it "is offered to a safeguarding lead, off until they tick it" do
        create(:event_role_assignment, user: staff, event: event, role: "safeguarding_lead")

        get pair_reader_path(code: pairing.formatted_user_code)
        expect(response.body).to include("Show whether each person has a freedom waiver")

        post pair_reader_path, params: { code: pairing.formatted_user_code, event_id: event.id, name: "Door 1", scan_context_id: check_in.id, show_freedom_waiver: "1" }
        expect(event.readers.sole.settings).to eq("show_freedom_waiver" => true)
      end
    end
  end

  it "turns away someone with no event they can change" do
    read_only = create(:user)
    create(:event_role_assignment, user: read_only, event: event, role: "read_only")
    sign_in read_only

    get pair_reader_path(code: pairing.formatted_user_code)

    expect(response).to have_http_status(:forbidden)
    expect(response.body).to include("You can't pair a reader")
    expect(response.body).not_to include("pm3-0a1b2c")

    post pair_reader_path, params: { code: pairing.formatted_user_code, event_id: event.id, name: "Door 1" }
    expect(response).to have_http_status(:forbidden)
    expect(Reader.count).to eq(0)
  end
end
