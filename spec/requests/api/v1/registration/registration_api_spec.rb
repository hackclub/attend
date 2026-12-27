require "rails_helper"

# The Registration API: what an event's own registration site calls for a
# participant, with a token that reaches that one registration.
RSpec.describe "Registration API", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, registration_site_origins: [ "https://register.example.com" ]) }
  let(:user) { create(:user) }
  let(:birthday) { (18.years.ago - 1.month).to_date }
  let(:participant) { create(:participant, user: user, email: user.email, date_of_birth: birthday) }
  let!(:registration) { create(:participant_event, participant: participant, event: event, status: :in_progress) }
  let(:token) { RegistrationToken.generate_for(registration, user: user).token }
  let(:headers) { { "Authorization" => "Bearer #{token}" } }

  # Nothing here is about DocuSeal: with sending paused there are no
  # documents to sign and a registration can be submitted without them.
  before { allow(Setting).to receive(:waiver_sending_paused?).and_return(true) }

  def json = JSON.parse(response.body)
  def section(key) = json.dig("registration", "sections").find { |s| s["key"] == key }

  def health_answers
    { medical: { section_response: "nothing_to_add" }, dietary: { section_response: "details", diet_type: "vegetarian" },
      accessibility: { section_response: "nothing_to_add" } }
  end

  def travel_answers
    day = event.starts_at.to_date
    {
      inbound: { arrangement_status: "confirmed", mode: "car", origin_address: "1 Example Street, Springfield",
                 expected_arrival_time: "#{day}T10:00" },
      outbound: { arrangement_status: "confirmed", mode: "car", origin_address: "1 Example Street, Springfield",
                  departure_time: "#{event.ends_at.to_date}T16:00" }
    }
  end

  describe "authentication" do
    it "refuses a request with no token" do
      get api_v1_registration_path
      expect(response).to have_http_status(:unauthorized)
      expect(json["code"]).to eq("unauthorized")
    end

    it "refuses an expired token" do
      headers
      travel_to(3.hours.from_now) { get api_v1_registration_path, headers: headers }
      expect(response).to have_http_status(:unauthorized)
    end

    it "refuses a signing token, an event API key and a staff token" do
      signing = RegistrationToken.generate_for(registration, user: user, purpose: :signing, return_url: "https://register.example.com/done").token
      api_key = EventApiToken.generate_for(event, user: create(:user), name: "Site").token
      mobile = MobileToken.generate_for(create(:user)).token

      [ signing, api_key, mobile ].each do |credential|
        get api_v1_registration_path, headers: { "Authorization" => "Bearer #{credential}" }
        expect(response).to have_http_status(:unauthorized)
      end
    end

    it "stops working once the session is ended" do
      delete api_v1_registration_session_path, headers: headers
      expect(response).to have_http_status(:no_content)

      get api_v1_registration_path, headers: headers
      expect(response).to have_http_status(:unauthorized)
    end

    it "shuts out someone banned after their session started" do
      headers
      create(:ban, email: user.email)

      get api_v1_registration_path, headers: headers

      expect(response).to have_http_status(:forbidden)
      expect(json["code"]).to eq("banned")
    end

    it "only ever reaches the token's own registration" do
      other = create(:participant_event, event: event, status: :in_progress)
      other.participant.update!(preferred_name: "Someone Else")

      get api_v1_registration_profile_path, headers: headers

      expect(json.dig("profile", "email")).to eq(participant.email)
      expect(response.body).not_to include("Someone Else")
    end
  end

  describe "cross-origin requests" do
    it "lets the event's registration site read the answer" do
      get api_v1_registration_path, headers: headers.merge("Origin" => "https://register.example.com")

      expect(response.headers["Access-Control-Allow-Origin"]).to eq("https://register.example.com")
      expect(response.headers["Vary"]).to include("Origin")
    end

    it "gives any other origin no CORS headers" do
      get api_v1_registration_path, headers: headers.merge("Origin" => "https://elsewhere.example.com")

      expect(response.headers["Access-Control-Allow-Origin"]).to be_nil
    end

    it "answers a preflight, which carries no token" do
      process :options, api_v1_registration_profile_path, headers: {
        "Origin" => "https://register.example.com", "Access-Control-Request-Method" => "PUT"
      }

      expect(response).to have_http_status(:no_content)
      expect(response.headers["Access-Control-Allow-Origin"]).to eq("https://register.example.com")
      expect(response.headers["Access-Control-Allow-Methods"]).to include("PUT")
      expect(response.headers["Access-Control-Allow-Headers"]).to include("Authorization")
    end
  end

  describe "the overview and schema" do
    it "describes where the registration stands" do
      get api_v1_registration_path, headers: headers

      expect(response).to have_http_status(:ok)
      expect(json["registration"]).to include(
        "id" => registration.id, "status" => "in_progress", "submitted" => false, "requires_guardian" => false,
        "can_submit" => false, "next_action" => "complete_sections"
      )
      expect(json.dig("registration", "sections").map { |s| s["key"] }).to include("profile", "health", "emergency_contacts", "documents")
      expect(json.dig("registration", "sections").map { |s| s["key"] }).not_to include("guardian", "review")
    end

    it "describes the event's form" do
      get api_v1_registration_schema_path, headers: headers

      expect(response).to have_http_status(:ok)
      expect(json.dig("schema", "event", "slug")).to eq(event.slug)
      expect(json.dig("schema", "sections")).to include("profile", "health")
      expect(json.dig("schema", "options", "tshirt_size")).to include("M")
      expect(json.dig("schema", "options", "health_section_response")).to include("details", "nothing_to_add")
    end
  end

  describe "an adult's registration, start to finish" do
    it "fills in each section and submits" do
      put api_v1_registration_profile_path, headers: headers, as: :json, params: { profile: {
        legal_first_name: "Robin", legal_last_name: "Example", preferred_name: "Rob", phone: "+14155550123",
        date_of_birth: birthday.iso8601, tshirt_size: "M", country_of_residence: "us"
      } }
      expect(response).to have_http_status(:ok), response.body
      expect(json["profile"]).to include("legal_first_name" => "Robin", "tshirt_size" => "M", "country_of_residence" => "United States")
      expect(section("profile")).to include("complete" => true)

      if registration.event.travel_enabled?
        put api_v1_registration_travel_path, headers: headers, as: :json, params: { travel: travel_answers }
        expect(response).to have_http_status(:ok), response.body
        expect(json.dig("travel", "inbound", "mode")).to eq("car")
      end

      if registration.event.accommodation_enabled?
        put api_v1_registration_accommodation_path, headers: headers, as: :json,
          params: { accommodation: { gender_base: "female", roommate_preferences: "Sam" } }
        expect(response).to have_http_status(:ok), response.body
      end

      put api_v1_registration_health_path, headers: headers, as: :json, params: { health: health_answers }
      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("health", "dietary", "diet_type")).to eq("vegetarian")
      expect(section("health")).to include("complete" => true)

      put api_v1_registration_emergency_contacts_path, headers: headers, as: :json, params: { emergency_contacts: [
        { name: "Ada Example", phone: "+14155550199", relationship: "Parent" }
      ] }
      expect(response).to have_http_status(:ok), response.body
      expect(json["emergency_contacts"].first).to include("name" => "Ada Example", "priority" => 1)
      expect(json["registration"]).to include("can_submit" => true, "next_action" => "submit")

      post api_v1_registration_submit_path, headers: headers, as: :json,
        params: { code_of_conduct_accepted: true, signature: "Robin Example" }
      expect(response).to have_http_status(:ok), response.body
      expect(json["registration"]).to include("submitted" => true, "can_submit" => false)
      expect(registration.reload.code_of_conduct_signature).to eq("Robin Example")
    end

    it "won't submit with sections missing, and records nothing" do
      post api_v1_registration_submit_path, headers: headers, as: :json,
        params: { code_of_conduct_accepted: true, signature: "Robin Example" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["code"]).to be_in(%w[steps_incomplete emergency_contact_missing])
      expect(registration.reload.code_of_conduct_accepted_at).to be_nil
    end

    it "won't submit without the code of conduct accepted" do
      fill_in_registration_answers(registration)
      participant.update!(tshirt_size: "M")

      post api_v1_registration_submit_path, headers: headers, as: :json, params: { signature: "Robin Example" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["code"]).to eq("code_of_conduct_required")
      expect(registration.reload.code_of_conduct_accepted_at).to be_nil
    end

    it "won't submit twice" do
      fill_in_registration_answers(registration)
      participant.update!(tshirt_size: "M")
      2.times do
        post api_v1_registration_submit_path, headers: headers, as: :json,
          params: { code_of_conduct_accepted: true, signature: "Robin Example" }
      end

      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("already_submitted")
    end
  end

  describe "sections" do
    it "reports a bad profile field by name" do
      put api_v1_registration_profile_path, headers: headers, as: :json,
        params: { profile: { legal_first_name: "Robin", legal_last_name: "Example", tshirt_size: "M", country_of_residence: "Atlantis" } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["errors"].map { |e| e["field"] }).to include("country_of_residence")
    end

    it "holds someone whose birthday ages them out of the event" do
      put api_v1_registration_profile_path, headers: headers, as: :json, params: { profile: {
        legal_first_name: "Robin", legal_last_name: "Example", tshirt_size: "M", date_of_birth: 30.years.ago.to_date.iso8601
      } }

      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("too_old")
      expect(json.dig("registration", "too_old")).to be(true)
      expect(json.dig("registration", "next_action")).to eq("contact_staff")
    end

    it "answers an unknown option with the field, not a server error", :raise_exceptions do
      skip "travel is off for this event" unless event.travel_enabled?

      put api_v1_registration_travel_path, headers: headers, as: :json,
        params: { travel: { inbound: { arrangement_status: "teleporting" }, outbound: { arrangement_status: "confirmed" } } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["errors"]).to include("field" => "arrangement_status", "message" => "Not one of the allowed values")
      expect(registration.reload.travel_inbound).to be_nil
    end

    it "needs all three health answers together" do
      put api_v1_registration_health_path, headers: headers, as: :json,
        params: { health: { medical: { section_response: "nothing_to_add" } } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["errors"].map { |e| e["field"] }).to contain_exactly("dietary", "accessibility")
      expect(registration.reload.medical).to be_nil
    end

    it "replaces the emergency contact list, removing any contact left out" do
      first = registration.emergency_contacts.create!(name: "Ada Example", phone: "+14155550123")
      registration.emergency_contacts.create!(name: "Old Contact", phone: "+14155550124", priority: 2)

      put api_v1_registration_emergency_contacts_path, headers: headers, as: :json, params: { emergency_contacts: [
        { id: first.id, name: "Ada Renamed", phone: "+14155550123" },
        { name: "New Contact", phone: "+14155550125" }
      ] }

      expect(response).to have_http_status(:ok), response.body
      expect(registration.emergency_contacts.reload.map(&:name)).to contain_exactly("Ada Renamed", "New Contact")
    end

    it "won't touch a contact that belongs to another registration" do
      foreign = create(:participant_event, event: event).emergency_contacts.create!(name: "Not Theirs", phone: "+14155550126")

      put api_v1_registration_emergency_contacts_path, headers: headers, as: :json,
        params: { emergency_contacts: [ { id: foreign.id, name: "Hijacked", phone: "+14155550127" } ] }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(foreign.reload.name).to eq("Not Theirs")
    end

    it "has no guardian section for an adult" do
      get api_v1_registration_guardian_path, headers: headers

      expect(response).to have_http_status(:not_found)
      expect(json["code"]).to eq("not_applicable")
    end

    it "takes a headshot as a multipart upload" do
      photo = Rack::Test::UploadedFile.new(Rails.root.join("spec/fixtures/files/headshot.png"), "image/png")

      post headshot_api_v1_registration_profile_path, headers: headers, params: { headshot: photo }

      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("profile", "headshot_url")).to be_present
      expect(participant.reload.headshot).to be_attached
    end
  end

  describe "a minor's registration" do
    let(:birthday) { 16.years.ago.to_date }

    it "asks for a guardian instead of emergency contacts" do
      get api_v1_registration_path, headers: headers

      expect(json["registration"]).to include("requires_guardian" => true)
      expect(json.dig("registration", "sections").map { |s| s["key"] }).to include("guardian")
      expect(json.dig("registration", "sections").map { |s| s["key"] }).not_to include("emergency_contacts")

      get api_v1_registration_emergency_contacts_path, headers: headers
      expect(response).to have_http_status(:not_found)
    end

    it "saves the guardian's details without emailing them, then invites them on submit" do
      fill_in_registration_answers(registration)
      participant.update!(tshirt_size: "M")
      allow(Setting).to receive(:waiver_sending_paused?).and_return(false)
      allow(event).to receive(:guardian_invites_locked?).and_return(false)

      expect {
        put api_v1_registration_guardian_path, headers: headers, as: :json, params: { guardian: {
          first_name: "Jane", last_name: "Guardian", email: "jane.guardian@example.com", phone: "+14155550188", relationship: "Parent"
        } }
      }.to change(registration.guardian_participant_events, :count).by(1)
      expect(response).to have_http_status(:ok), response.body
      expect(json["guardian"]).to include("email" => "jane.guardian@example.com", "relationship" => "Parent")
      expect(json.dig("registration", "guardian")).to include("added" => true, "invited" => false)

      # The waiver would be prepared on DocuSeal; that job is the proof.
      registration.consents.create!(consent_type: :waiver, status: :signed, signed_at: Time.current, participant_signed_at: Time.current)

      post api_v1_registration_submit_path, headers: headers, as: :json,
        params: { code_of_conduct_accepted: true, signature: "Robin Example" }

      expect(response).to have_http_status(:ok), response.body
      expect(json["registration"]).to include("submitted" => true, "locked" => true)
      expect(registration.reload.status).to eq("awaiting_guardian")
    end

    it "won't submit without a guardian, and records nothing" do
      fill_in_registration_answers(registration)
      participant.update!(tshirt_size: "M")

      post api_v1_registration_submit_path, headers: headers, as: :json,
        params: { code_of_conduct_accepted: true, signature: "Robin Example" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["code"]).to eq("guardian_missing")
      expect(registration.reload.code_of_conduct_accepted_at).to be_nil
    end

    it "locks the answers once submitted" do
      fill_in_registration_answers(registration)
      create(:guardian_participant_event, participant_event: registration)
      registration.update_columns(code_of_conduct_accepted_at: Time.current)

      put api_v1_registration_health_path, headers: headers, as: :json, params: { health: health_answers }

      expect(response).to have_http_status(:conflict)
      expect(json["code"]).to eq("locked")
    end
  end

  describe "a registration staff have ended", :fiat_registrations do
    before { registration.update_columns(status: "withdrawn") }

    it "can be read but not changed" do
      get api_v1_registration_path, headers: headers
      expect(response).to have_http_status(:ok)
      expect(json["registration"]).to include("status" => "withdrawn", "next_action" => "none", "can_submit" => false)

      put api_v1_registration_health_path, headers: headers, as: :json, params: { health: health_answers }
      expect(response).to have_http_status(:forbidden)
      expect(json["code"]).to eq("inactive")
      expect(registration.reload.medical).to be_nil
    end
  end

  describe "documents" do
    it "lists what there is to sign" do
      get api_v1_registration_documents_path, headers: headers

      expect(response).to have_http_status(:ok)
      expect(json["documents"]).to include("paused" => true)
    end

    it "hands out a signing link that returns to the event's site" do
      allow(Setting).to receive(:waiver_sending_paused?).and_return(false)

      expect {
        post api_v1_registration_documents_signing_session_path, headers: headers, as: :json,
          params: { return_url: "https://register.example.com/documents/done" }
      }.to have_enqueued_job(DocusealJobs::CreateAdultWaiverJob)

      expect(response).to have_http_status(:created), response.body
      signing = RegistrationToken.find_by_token(json["url"].split("/").last, purpose: :signing)
      expect(signing.participant_event).to eq(registration)
      expect(signing.return_url).to eq("https://register.example.com/documents/done")
      expect(json["url"]).to include("/sign/")
    end

    it "won't send anyone back to an address that isn't the event's site" do
      allow(Setting).to receive(:waiver_sending_paused?).and_return(false)

      expect {
        post api_v1_registration_documents_signing_session_path, headers: headers, as: :json,
          params: { return_url: "https://evil.example.net/steal" }
      }.not_to change(RegistrationToken.signing, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["code"]).to eq("return_url_not_allowed")
    end
  end

  it "audit-logs each change with where it came from" do
    expect {
      put api_v1_registration_health_path, headers: headers, as: :json, params: { health: health_answers }
    }.to change { AuditLog.where("metadata->>'source' = ?", "registration_api").count }.by(1)

    expect(AuditLog.where("metadata->>'source' = ?", "registration_api").last.metadata).to include("section" => "health")
  end
end
