require "rails_helper"

RSpec.describe "Staff granting guardian authority", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:user) { create(:user) }
  let(:registration) do
    create(:participant_event, event: event, status: :awaiting_guardian,
      participant: create(:participant, user: create(:user, oidc_claims: { "verification_status" => "verified" })))
  end
  let(:guardian) { create(:guardian, :with_address) }
  let!(:link) { create(:guardian_participant_event, participant_event: registration, guardian: guardian) }

  def sign_in_with_role(role)
    create(:event_role_assignment, event: event, user: user, role: role)
    sign_in user
  end

  def link_guardian
    post link_guardian_admin_event_participant_path(event, registration), params: {
      guardian_first_name: "Robin", guardian_last_name: "Example",
      guardian_email: user.email, guardian_phone: "+12025550188", guardian_relationship: "Parent"
    }
  end

  def update_guardian(attributes)
    patch admin_event_participant_guardian_path(event, registration, link), params: { guardian: attributes }
  end

  %w[ops limited safeguarding_lead].each do |role|
    it "does not let #{role} link their own address to another attendee" do
      sign_in_with_role(role)

      expect { link_guardian }.not_to change { [ Guardian.count, GuardianParticipantEvent.count ] }
      expect(flash[:alert]).to include("not authorized")
      expect(registration.guardians.reload).to eq([ guardian ])

      get admin_event_participant_path(event, registration)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(link_guardian_admin_event_participant_path(event, registration))
    end
  end

  %w[ops safeguarding_lead].each do |role|
    it "does not let #{role} redirect an existing guardian's login contacts" do
      sign_in_with_role(role)
      token = link.generate_invite_token!

      [ { email: user.email }, { phone: "+12025550188" }, { email: user.email, city: "Shelbyville" } ].each do |attributes|
        expect { update_guardian(attributes) }.not_to change { guardian.reload.attributes }
        expect(flash[:alert]).to include("not authorized")
        expect(GuardianParticipantEvent.find_by_invite_token!(token)).to eq(link)
      end
    end
  end

  it "keeps ops corrections separate from login contacts" do
    sign_in_with_role("ops")

    get edit_admin_event_participant_guardian_path(event, registration, link)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.at_css('input[name="guardian[email]"]')["disabled"]).not_to be_nil
    expect(response.parsed_body.at_css('input[name="guardian[phone]"]')["disabled"]).not_to be_nil

    update_guardian(legal_first_name: "Janet", city: "Shelbyville")
    expect(guardian.reload).to have_attributes(legal_first_name: "Janet", city: "Shelbyville")
  end

  it "lets event admins link guardians and correct their login contacts" do
    sign_in_with_role("event_admin")

    get admin_event_participant_path(event, registration)
    expect(response.body).to include(link_guardian_admin_event_participant_path(event, registration))
    expect { link_guardian }.to change { registration.guardians.count }.by(1)

    update_guardian(email: "corrected@example.com", phone: "+12025550188")
    expect(guardian.reload).to have_attributes(email: "corrected@example.com", phone: "+12025550188")
  end
end
