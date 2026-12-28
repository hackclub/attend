require "rails_helper"

# The support email is the sender of everything participants and guardians
# get, so only event admins choose whose address that is.
RSpec.describe "Who may change an event's support email", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, support_email: "lantern@hackclub.com") }

  def sign_in_with_role(role)
    sign_in create(:event_role_assignment, event: event, user: create(:user), role: role).user
  end

  %w[limited safeguarding_lead ops].each do |role|
    it "keeps the address for #{role} staff, who can still rename the event" do
      sign_in_with_role(role)

      patch admin_event_path(event), params: { event: { name: "Fictional Fest", support_email: "someone.else@hackclub.com" } }
      expect(event.reload).to have_attributes(name: "Fictional Fest", support_email: "lantern@hackclub.com")

      get edit_admin_event_path(event)
      expect(response.body).to include("lantern@hackclub.com")
      expect(response.body).not_to include("event[support_email]")
    end
  end

  it "lets an event admin change it" do
    sign_in_with_role("event_admin")

    get edit_admin_event_path(event)
    expect(response.body).to include("event[support_email]")
    patch admin_event_path(event), params: { event: { support_email: "fest@hackclub.com" } }
    expect(event.reload.support_email).to eq("fest@hackclub.com")
  end
end
