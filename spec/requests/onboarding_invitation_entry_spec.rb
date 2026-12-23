require "rails_helper"

RSpec.describe "onboarding invitation entry", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) do
    create(:event,
      name: "Trailblazer",
      starts_at: Time.zone.local(2026, 10, 2, 9),
      ends_at: Time.zone.local(2026, 10, 4, 17),
      venue_name: "Summit Hall",
      location_city: "Oakland",
      support_email: "trailblazer@hackclub.com")
  end
  let(:invitation) { create(:invitation, event: event, email: "invited@example.com", sent_at: Time.current) }

  it "shows the invited event before authentication" do
    get onboarding_path(invite: invitation.token)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Register for Trailblazer")
    expect(response.body).to include("October 2 - 4, 2026")
    expect(response.body).to include("Summit Hall")
    expect(response.body).to include("clear photo of your face")
    expect(response.body).to include("guardian contact details if you will be under 18")
    expect(response.body).to include(user_hack_club_omniauth_authorize_path)
    expect(response.body).to include("trailblazer@hackclub.com")
  end

  it "prefills Hack Club Auth's signup form from the invitation alone" do
    create(:participant, email: "invited@example.com", legal_first_name: "Daniel", legal_last_name: "Example",
      date_of_birth: Date.new(2009, 4, 2), phone: "+12025550143", country_of_residence: "United States")
    invitation.update!(name: "Dana Lee")
    get onboarding_path(invite: invitation.token)

    post user_hack_club_omniauth_authorize_path

    uri = URI.parse(response.location)
    query = Rack::Utils.parse_query(uri.query)
    expect(uri.host).to eq("auth.hackclub.com")
    expect(query).to include(
      "login_hint" => "invited@example.com", "email" => "invited@example.com",
      "first_name" => "Dana", "last_name" => "Lee"
    )
    expect(query.keys).not_to include("birthday", "phone_number", "country")
  end

  it "returns a matching account to the invited event after authentication" do
    get onboarding_path(invite: invitation.token)
    user = create(:user, email: invitation.email)

    sign_in user

    expect {
      get onboarding_path
    }.to change(ParticipantEvent, :count).by(1)

    participant_event = ParticipantEvent.last
    expect(participant_event.event).to eq(event)
    expect(participant_event.participant.user).to eq(user)
    expect(invitation.reload).to be_accepted
    expect(response).to redirect_to(onboarding_welcome_path(event_id: event.id))

    delete destroy_user_session_path
    expect(response).to redirect_to(root_path)
  end

  it "starts a new registrant's profile from their Hack Club account, with its primary address" do
    sign_in create(:user, email: invitation.email, oidc_claims: {
      "legal_first_name" => "Dana", "legal_last_name" => "Lee", "addresses" => [
        { "id" => "addr!school", "line_1" => "3 Example Lane", "city" => "Sample Town", "country" => "US" },
        { "id" => "addr!home", "line_1" => "2 Sample Road", "line_2" => "Unit 1", "city" => "Example City", "state" => "VT",
          "postal_code" => "05401", "country" => "US", "primary" => true }
      ]
    })

    get onboarding_path(invite: invitation.token)

    expect(Participant.find_by!(email: invitation.email)).to have_attributes(legal_first_name: "Dana", address_line_1: "2 Sample Road",
      address_line_2: "Unit 1", city: "Example City", state: "VT", postal_code: "05401", country_of_residence: "US")
  end

  it "fills a registrant's missing address from the one address an older sign-in kept" do
    user = create(:user, email: invitation.email, oidc_claims: {
      "address" => { "street_address" => "15 Example Rd", "locality" => "Sample Town", "region" => "VT", "country" => "US" }
    })
    participant = create(:participant, email: invitation.email, user: user)
    sign_in user

    get onboarding_path(invite: invitation.token)

    expect(participant.reload).to have_attributes(address_line_1: "15 Example Rd", city: "Sample Town", state: "VT")
  end

  it "links an imported registrant whose phone the model would now reject" do
    participant = create(:participant, email: invitation.email, user: nil)
    participant.update_column(:phone, "call the office")
    user = create(:user, email: invitation.email)
    sign_in user

    get onboarding_path(invite: invitation.token)

    expect(response).to redirect_to(onboarding_welcome_path(event_id: event.id))
    expect(participant.reload.user).to eq(user)
    expect(participant.phone).to eq("call the office")
  end

  it "links the oldest of several unclaimed records with the same email" do
    newer = create(:participant, email: invitation.email, user: nil, created_at: 1.day.ago)
    older = create(:participant, email: invitation.email, user: nil, created_at: 2.days.ago)
    user = create(:user, email: invitation.email)
    sign_in user

    get onboarding_path(invite: invitation.token)

    expect(older.reload.user).to eq(user)
    expect(newer.reload.user).to be_nil
  end

  # Staff, API keys and guardian links can all put someone else's address on
  # a participant, so a matching email can't be what decides who owns it.
  describe "a participant with this email that belongs to another account" do
    let(:owner) { create(:user, email: "owner@example.com") }
    let!(:owned) do
      create(:participant, email: invitation.email, user: owner, legal_first_name: "Robin", date_of_birth: Date.new(2008, 1, 15))
    end
    let(:user) { create(:user, email: invitation.email) }

    before { sign_in user }

    it "stays with its owner, and the new account gets a record of its own" do
      expect {
        get onboarding_path(invite: invitation.token)
      }.to change(Participant, :count).by(1)

      expect(response).to redirect_to(onboarding_welcome_path(event_id: event.id))
      expect(owned.reload.user).to eq(owner)
      expect(owned.participant_events).to be_empty
      expect(user.reload.participant).not_to eq(owned)
      expect(user.participant).to have_attributes(email: invitation.email, date_of_birth: nil)
      expect(user.participant.legal_first_name).not_to eq("Robin")
      expect(user.participant.participant_events.sole.event).to eq(event)
    end

    it "doesn't open its registration through a direct link to the event" do
      registration = create(:participant_event, participant: owned, event: event)
      invitation.destroy!

      get onboarding_path(event_id: event.id)

      expect(response).to redirect_to(dashboard_path)
      expect(owned.reload.user).to eq(owner)
      expect(registration.reload.participant).to eq(owned)
    end

    it "doesn't resume its registration from an accepted invitation" do
      create(:participant_event, participant: owned, event: event)
      invitation.update!(accepted_at: 1.day.ago)

      expect {
        get onboarding_path(invite: invitation.token)
      }.to not_change(Participant, :count).and not_change(ParticipantEvent, :count)

      expect(response).to have_http_status(:gone)
      expect(owned.reload.user).to eq(owner)
    end

    it "is passed over for an unclaimed record with the same email" do
      imported = create(:participant, email: invitation.email, user: nil)

      expect {
        get onboarding_path(invite: invitation.token)
      }.not_to change(Participant, :count)

      expect(imported.reload.user).to eq(user)
      expect(owned.reload.user).to eq(owner)
    end
  end

  it "explains an account mismatch before linking or creating records" do
    user = create(:user, email: "wrong@example.com")
    sign_in user

    expect {
      get onboarding_path(invite: invitation.token)
    }.to not_change(Participant, :count).and not_change(ParticipantEvent, :count)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("This invitation was sent to invited@example.com")
    expect(response.body).to include("You're signed in as wrong@example.com")
    expect(response.body).to include("Switch Hack Club Account")
    expect(response.body).to include(destroy_user_session_path)
    expect(response.body).to include("trailblazer@hackclub.com")
    expect(invitation.reload).not_to be_accepted
  end

  it "keeps the invited event while switching accounts" do
    sign_in create(:user, email: "wrong@example.com")
    get onboarding_path(invite: invitation.token)

    delete destroy_user_session_path

    expect(response).to redirect_to(onboarding_path(invite: invitation.token))
    follow_redirect!
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Register for Trailblazer")
    expect(response.body).to include("Continue with Hack Club")

    sign_in create(:user, email: invitation.email)

    expect {
      get onboarding_path
    }.to change(ParticipantEvent, :count).by(1)

    expect(ParticipantEvent.last.event).to eq(event)
    expect(invitation.reload).to be_accepted
    expect(response).to redirect_to(onboarding_welcome_path(event_id: event.id))
  end

  describe "groups chosen at invite time" do
    let(:mentors) { create(:group, event: event, name: "Mentors") }
    let(:builders) { create(:group, event: event, name: "Builders") }
    let(:elsewhere) { create(:group, name: "Another event's group") }

    before do
      event.update!(groups_enabled: true)
      invitation.update!(group_ids: [ mentors.id, builders.id, elsewhere.id ])
    end

    it "puts someone who follows the link while signed in into those groups" do
      sign_in create(:user, email: invitation.email)

      get onboarding_path(invite: invitation.token)

      expect(ParticipantEvent.find_by!(event: event).groups).to contain_exactly(mentors, builders)
      expect(invitation.reload).to be_accepted
    end

    it "puts someone who signs in after following the link into those groups" do
      get onboarding_path(invite: invitation.token)
      sign_in create(:user, email: invitation.email)

      get onboarding_path

      expect(ParticipantEvent.find_by!(event: event).groups).to contain_exactly(mentors, builders)
      expect(invitation.reload).to be_accepted
    end
  end

  it "does not use an already accepted invitation to create another registration" do
    invitation.update!(accepted_at: 1.day.ago)
    sign_in create(:user, email: invitation.email)

    expect {
      get onboarding_path(invite: invitation.token)
    }.to not_change(Participant, :count).and not_change(ParticipantEvent, :count)

    expect(response).to have_http_status(:gone)
    expect(response.body).to include("This invitation has already been used")
    expect(response.body).to include("trailblazer@hackclub.com")
  end

  it "lets the matching account resume an existing registration from an accepted invitation" do
    user = create(:user, email: invitation.email)
    participant = create(:participant, email: invitation.email, user: user)
    participant_event = create(:participant_event, participant: participant, event: event, onboarding_step: 0)
    invitation.update!(accepted_at: 1.day.ago)
    sign_in user

    expect {
      get onboarding_path(invite: invitation.token)
    }.to not_change(ParticipantEvent, :count)

    expect(response).to redirect_to(onboarding_welcome_path(event_id: event.id))
    expect(participant_event.reload.event).to eq(event)

    delete destroy_user_session_path
    expect(response).to redirect_to(root_path)
  end

  it "gives an expired invitation an event-specific support route without granting access" do
    invitation.update_column(:expires_at, 1.day.ago)

    expect {
      get onboarding_path(invite: invitation.token)
    }.to not_change(Participant, :count).and not_change(ParticipantEvent, :count)

    expect(response).to have_http_status(:gone)
    expect(response.body).to include("This invitation has expired")
    expect(response.body).to include("Trailblazer")
    expect(response.body).to include("trailblazer@hackclub.com")
    expect(response.body).to include("Sign in to resume")
    expect(invitation.reload).not_to be_accepted
  end

  it "lets the matching account resume an existing registration from an expired link" do
    user = create(:user, email: invitation.email)
    participant = create(:participant, email: invitation.email, user: user)
    create(:participant_event, participant: participant, event: event, onboarding_step: 0)
    # Starting a registration accepts its invitation; this is one started
    # before that, so only the expired link could accept it here.
    invitation.update_columns(expires_at: 1.day.ago, accepted_at: nil)
    sign_in user

    get onboarding_path(invite: invitation.token)

    expect(response).to redirect_to(onboarding_welcome_path(event_id: event.id))
    expect(invitation.reload).not_to be_accepted
  end

  it "does not use an expired invitation to create a registration" do
    invitation.update_column(:expires_at, 1.day.ago)
    sign_in create(:user, email: invitation.email)

    expect {
      get onboarding_path(invite: invitation.token)
    }.to not_change(Participant, :count).and not_change(ParticipantEvent, :count)

    expect(response).to have_http_status(:gone)
    expect(response.body).to include("request a new invitation")
  end

  it "shows a generic recovery route for an invalid invitation" do
    get onboarding_path(invite: "not-a-real-token")

    expect(response).to have_http_status(:not_found)
    expect(response.body).to include("This invitation link is invalid")
    expect(response.body).to include("team@hackclub.com")
    expect(response.body).not_to include("Trailblazer")
  end

  it "keeps an explicit event continuation ahead of stale invitation context" do
    other_event = create(:event)
    user = create(:user, email: "wrong@example.com")
    participant = create(:participant, email: user.email, user: user)
    create(:participant_event, participant: participant, event: other_event, onboarding_step: 0)
    sign_in user
    get onboarding_path(invite: invitation.token)

    get onboarding_path(event_id: other_event.id)

    expect(response).to redirect_to(onboarding_welcome_path(event_id: other_event.id))
  end

  it "stores a signed-out explicit event continuation ahead of stale invitation context" do
    other_event = create(:event)
    user = create(:user, email: "returning@example.com")
    participant = create(:participant, email: user.email, user: user)
    create(:participant_event, participant: participant, event: other_event, onboarding_step: 0)

    get onboarding_path(invite: invitation.token)
    get onboarding_path(event_id: other_event.id)

    stored_continuation = request.session["user_return_to"]
    expect(stored_continuation).to eq(onboarding_path(event_id: other_event.id))
    expect(request.session[:invitation_token]).to be_nil

    sign_in user
    get stored_continuation
    expect(response).to redirect_to(onboarding_welcome_path(event_id: other_event.id))
    expect(invitation.reload).not_to be_accepted
  end
end
