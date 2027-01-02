require "rails_helper"

RSpec.describe "Api::V1::RegistrationSessions", type: :request do
  let(:event) { create(:event) }
  let(:staff) { create(:user) }
  let!(:api_key) { EventApiToken.generate_for(event, user: staff, name: "Registration site").token }
  let(:headers) { { "Authorization" => "Bearer #{api_key}" } }
  let(:identity) { { "id" => "ident!abc123", "primary_email" => "Robin@Example.com", "first_name" => "Robin", "last_name" => "Example" } }

  def stub_hack_club_auth(status: 200, body: { identity: identity })
    stub_request(:get, HackClubAuth::Identity::ME_URL)
      .with(headers: { "Authorization" => "Bearer hca-token" })
      .to_return(status: status, body: body.to_json, headers: { "Content-Type" => "application/json" })
  end

  def exchange(params = {}, with: headers)
    post api_v1_event_registration_sessions_path(event), params: { hack_club_access_token: "hca-token" }.merge(params),
      headers: with, as: :json
  end

  def json = JSON.parse(response.body)

  it "starts a registration for someone new when asked to register them" do
    stub_hack_club_auth

    expect { exchange({ register: true }) }.to change(ParticipantEvent, :count).by(1).and change(User, :count).by(1)

    expect(response).to have_http_status(:created)
    expect(json["token"]).to start_with("attr_")
    expect(json["registration"]).to include("status" => "in_progress", "submitted" => false)
    expect(json.dig("registration", "participant", "email")).to eq("robin@example.com")

    registration = ParticipantEvent.find(json.dig("registration", "id"))
    expect(registration.event).to eq(event)
    expect(registration.participant.legal_first_name).to eq("Robin")
    expect(registration.participant.user.hack_club_account_id).to eq("ident!abc123")
    expect(RegistrationToken.find_by_token(json["token"]).participant_event).to eq(registration)
  end

  it "doesn't register someone with no invitation unless asked to" do
    stub_hack_club_auth

    expect { exchange }.not_to change(ParticipantEvent, :count)

    expect(response).to have_http_status(:not_found)
    expect(json["code"]).to eq("not_invited")
  end

  it "opens the registration of someone the event already invited" do
    stub_hack_club_auth
    invited = create(:participant_event, event: event, status: :invited,
      participant: create(:participant, email: "robin@example.com"))

    expect { exchange }.not_to change(ParticipantEvent, :count)

    expect(response).to have_http_status(:created)
    expect(json.dig("registration", "id")).to eq(invited.id)
    expect(invited.reload).to be_in_progress
  end

  it "returns the same registration on a second sign-in" do
    stub_hack_club_auth
    exchange({ register: true })
    first = json.dig("registration", "id")

    expect { exchange({ register: true }) }.not_to change(ParticipantEvent, :count)
    expect(json.dig("registration", "id")).to eq(first)
  end

  context "when a returning account's stored email is out of date" do
    let!(:user) { create(:user, hack_club_account_id: identity["id"], email: "former@example.com") }

    before { stub_hack_club_auth }

    shared_examples "checking the current identity email" do
      it "doesn't claim an imported registration for the former address" do
        imported = create(:participant_event, event: event, status: :invited,
          participant: create(:participant, email: user.email))

        expect { exchange }.not_to change(RegistrationToken, :count)

        expect(response).to have_http_status(:not_found)
        expect(json["code"]).to eq("not_invited")
        expect(imported.reload).to be_invited
        expect(imported.participant.reload.user).to be_nil
      end

      it "claims an imported registration for the currently verified address" do
        imported = create(:participant_event, event: event, status: :invited,
          participant: create(:participant, email: "robin@example.com"))

        expect { exchange }.not_to change(ParticipantEvent, :count)

        expect(response).to have_http_status(:created)
        expect(json.dig("registration", "id")).to eq(imported.id)
        expect(imported.reload.participant.user).to eq(user)
        expect(RegistrationToken.find_by_token(json["token"]).participant_event).to eq(imported)
      end
    end

    include_examples "checking the current identity email"

    context "with a participant record already linked to the account" do
      let!(:participant) { create(:participant, user: user, email: user.email) }

      include_examples "checking the current identity email"

      it "still opens a registration already owned by the account" do
        owned = create(:participant_event, event: event, participant: participant)

        exchange

        expect(response).to have_http_status(:created)
        expect(json.dig("registration", "id")).to eq(owned.id)
      end
    end

    it "doesn't move another account's registration even when its email matches" do
      owner = create(:user)
      imported = create(:participant_event, event: event, status: :invited,
        participant: create(:participant, user: owner, email: "robin@example.com"))

      expect { exchange }.not_to change(RegistrationToken, :count)

      expect(response).to have_http_status(:not_found)
      expect(json["code"]).to eq("not_invited")
      expect(imported.reload.participant.user).to eq(owner)
    end

    it "doesn't use a sent invitation for the former address" do
      create(:invitation, event: event, email: user.email, sent_at: Time.current)

      expect { exchange }.not_to change(RegistrationToken, :count)

      expect(response).to have_http_status(:not_found)
      expect(json["code"]).to eq("not_invited")
      expect(ParticipantEvent.count).to eq(0)
    end

    it "uses a sent invitation for the currently verified address" do
      create(:invitation, event: event, email: "robin@example.com", sent_at: Time.current)

      exchange

      expect(response).to have_http_status(:created)
      registration = ParticipantEvent.find(json.dig("registration", "id"))
      expect(registration.participant.user).to eq(user)
      expect(registration.participant.email).to eq("robin@example.com")
    end

    it "starts a separate registration instead of claiming one for the former address" do
      imported = create(:participant_event, event: event, status: :invited,
        participant: create(:participant, email: user.email))

      expect { exchange({ register: true }) }.to change(ParticipantEvent, :count).by(1)

      expect(response).to have_http_status(:created)
      registration = ParticipantEvent.find(json.dig("registration", "id"))
      expect(registration).not_to eq(imported)
      expect(registration.participant.user).to eq(user)
      expect(registration.participant.email).to eq("robin@example.com")
      expect(imported.reload).to be_invited
      expect(imported.participant.reload.user).to be_nil
    end
  end

  it "refuses an access token Hack Club Auth rejects" do
    stub_hack_club_auth(status: 401, body: { error: "invalid_token" })

    exchange({ register: true })

    expect(response).to have_http_status(:unauthorized)
    expect(json["code"]).to eq("hack_club_token_invalid")
  end

  it "says so when Hack Club Auth can't be reached, rather than calling the token bad" do
    stub_request(:get, HackClubAuth::Identity::ME_URL).to_timeout

    exchange({ register: true })

    expect(response).to have_http_status(:service_unavailable)
    expect(json["code"]).to eq("hack_club_auth_unavailable")
  end

  it "needs the email scope" do
    stub_hack_club_auth(body: { identity: identity.except("primary_email") })

    exchange({ register: true })

    expect(response).to have_http_status(:unprocessable_entity)
    expect(json["code"]).to eq("hack_club_email_missing")
  end

  it "refuses a banned person" do
    stub_hack_club_auth
    create(:ban, email: "robin@example.com")

    expect { exchange({ register: true }) }.not_to change(ParticipantEvent, :count)

    expect(response).to have_http_status(:forbidden)
    expect(json["code"]).to eq("banned")
  end

  it "refuses another event's API key" do
    stub_hack_club_auth
    other_key = EventApiToken.generate_for(create(:event), user: staff, name: "Other").token

    exchange({ register: true }, with: { "Authorization" => "Bearer #{other_key}" })

    expect(response).to have_http_status(:forbidden)
    expect(ParticipantEvent.count).to eq(0)
  end

  it "refuses a signed-in person's own token: the exchange is for a site's server" do
    exchange({ register: true }, with: { "Authorization" => "Bearer #{MobileToken.generate_for(staff).token}" })

    expect(response).to have_http_status(:forbidden)
  end

  it "needs an API key at all" do
    exchange({ register: true }, with: {})

    expect(response).to have_http_status(:unauthorized)
  end
end
