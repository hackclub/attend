require "rails_helper"

RSpec.describe "Pending invitations on the dashboard", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { create(:user, email: "account@example.com") }
  let(:participant) { create(:participant, user: user, email: user.email) }

  before do
    create(:participant_event, participant: participant)
    sign_in user
  end

  it "shows the ones sent to the account's email" do
    invitation = create(:invitation, event: create(:event, name: "Example Summit"), email: "account@example.com", sent_at: 1.day.ago)

    get dashboard_path

    expect(response.body).to include("Example Summit", invitation.token)
  end

  it "doesn't show ones sent to another address that is on the participant" do
    participant.update!(email: "someone.else@example.com")
    invitation = create(:invitation, event: create(:event, name: "Example Summit"), email: "someone.else@example.com", sent_at: 1.day.ago)

    get dashboard_path

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include(invitation.token)
    expect(response.body).not_to include("Example Summit")
  end
end
