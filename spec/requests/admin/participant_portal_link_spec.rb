require "rails_helper"

# The guardian portal asks for nothing but the token in its address, so the
# participant page hands that address only to people who may have it. Staff can
# be registered for the event themselves, and may open their own page.
RSpec.describe "Admin participant page's guardian portal link", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:user) { create(:user) }
  let(:own_registration) do
    create(:participant_event, event: event, participant: create(:participant, user: user))
  end
  let(:other_registration) { create(:participant_event, event: event) }

  def guardian_token(participant_event)
    create(:guardian_participant_event, participant_event: participant_event).generate_invite_token!
  end

  %w[event_admin limited].each do |role|
    it "is left out of #{role} staff's own registration" do
      create(:event_role_assignment, user: user, event: event, role: role)
      token = guardian_token(own_registration)
      sign_in user

      get admin_event_participant_path(event, own_registration)

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(token)
      expect(response.body).not_to include("Copy portal link")
    end
  end

  it "is left out for someone whose staff role on the event doesn't include it" do
    create(:event_role_assignment, user: user, event: event, role: "read_only")
    create(:event_role_assignment, user: user, event: create(:event), role: "event_admin")
    token = guardian_token(own_registration)
    sign_in user

    get admin_event_participant_path(event, own_registration)

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include(token)
  end

  it "is left out of a registration imported under the event admin's address" do
    create(:event_role_assignment, user: user, event: event, role: "event_admin")
    imported = create(:participant_event, event: event, participant: create(:participant, user: nil, email: user.email))
    token = guardian_token(imported)
    sign_in user

    get admin_event_participant_path(event, imported)

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include(token)
    expect(response.body).not_to include("Copy portal link")
  end

  it "isn't made for staff on their own registration" do
    create(:event_role_assignment, user: user, event: event, role: "ops")
    gpe = create(:guardian_participant_event, participant_event: own_registration)
    sign_in user

    post guardian_portal_link_admin_event_participant_path(event, own_registration, guardian_participant_event_id: gpe.id)

    expect(gpe.reload.invite_token).to be_nil
  end

  %w[ops limited safeguarding_lead].each do |role|
    it "is neither shown to nor made for #{role} staff" do
      create(:event_role_assignment, user: user, event: event, role: role)
      token = guardian_token(other_registration)
      gpe = create(:guardian_participant_event, participant_event: other_registration)
      sign_in user

      get admin_event_participant_path(event, other_registration)

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(token)
      expect(response.body).not_to include("Copy portal link")

      post guardian_portal_link_admin_event_participant_path(event, other_registration, guardian_participant_event_id: gpe.id)

      expect(gpe.reload.invite_token).to be_nil
    end
  end

  it "is there for event admins on anyone else's registration" do
    create(:event_role_assignment, user: user, event: event, role: "event_admin")
    token = guardian_token(other_registration)
    sign_in user

    get admin_event_participant_path(event, other_registration)

    expect(response.body).to include(token)
  end
end
