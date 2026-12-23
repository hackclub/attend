require "rails_helper"

# Event staff are sometimes participants at their own event. A minor's guardian
# consents for them, so who that guardian is isn't theirs to decide as staff.
RSpec.describe "Staff and the guardian on their own registration", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:admin) { create(:user) }
  let(:registration) { registration_for(create(:participant, user: admin)) }
  let(:guardian) { create(:guardian, email: "parent@example.com") }
  let!(:link) { create(:guardian_participant_event, participant_event: registration, guardian: guardian, is_primary_guardian: true) }

  before do
    create(:event_role_assignment, event: event, user: admin, role: :event_admin)
    sign_in admin
  end

  def registration_for(participant)
    participant.update!(date_of_birth: 15.years.ago.to_date)
    create(:participant_event, event: event, participant: participant, status: :awaiting_guardian)
  end

  def edit_guardian(link)
    patch admin_event_participant_guardian_path(event, link.participant_event, link), params: { guardian: { email: "new@example.com" } }
  end

  def link_guardian(registration, email: "second@example.com")
    post link_guardian_admin_event_participant_path(event, registration), params: {
      guardian_first_name: "Robin", guardian_last_name: "Example", guardian_email: email, guardian_relationship: "Parent"
    }
  end

  def change_request(registration)
    RegistrationChangeRequest.create!(participant_event: registration, requested_by: admin, kind: :guardian,
      staff_audience: :event_admin, requested_changes: {
        "legal_first_name" => "Robin", "legal_last_name" => "Example", "email" => "third@example.com", "relationship" => "Parent"
      })
  end

  it "refuses to edit, link or replace that guardian, and hides the forms" do
    get edit_admin_event_participant_guardian_path(event, registration, link)
    expect(flash[:alert]).to include("another admin has to change their details")
    edit_guardian(link)
    expect(flash[:alert]).to include("another admin has to change their details")
    link_guardian(registration)
    expect(flash[:alert]).to include("another admin has to link a guardian")
    post replace_admin_event_participant_guardian_path(event, registration, link),
      params: { guardian: { legal_first_name: "Robin", legal_last_name: "Example", email: "second@example.com" } }

    expect(registration.guardians.reload.sole).to eq(guardian)
    expect(guardian.reload.email).to eq("parent@example.com")

    get admin_event_participant_path(event, registration)
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include(edit_admin_event_participant_guardian_path(event, registration, link),
      link_guardian_admin_event_participant_path(event, registration))
  end

  it "refuses it from a sibling's registration that shares the guardian" do
    sibling = create(:guardian_participant_event, participant_event: registration_for(create(:participant)), guardian: guardian)

    edit_guardian(sibling)

    expect(flash[:alert]).to include("another admin has to change their details")
    expect(guardian.reload.email).to eq("parent@example.com")
  end

  it "refuses to link that guardian to someone else, which would rewrite their details" do
    other = registration_for(create(:participant))

    expect { link_guardian(other, email: guardian.email) }.not_to change { guardian.reload.attributes }

    expect(flash[:alert]).to include("another admin has to change their details")
    expect(other.guardians).to be_empty
  end

  it "refuses to approve a change request on it, and shows no button for that" do
    request = change_request(registration)

    get admin_event_registration_change_request_path(event, request)
    expect(response.body).to include("another admin has to approve it")
    expect(response.body).not_to include(approve_admin_event_registration_change_request_path(event, request))

    patch approve_admin_event_registration_change_request_path(event, request)
    expect(flash[:alert]).to include("another admin has to approve it")
    expect(request.reload).to be_pending
    expect(registration.guardians.reload.sole).to eq(guardian)
  end

  it "recognises an imported registration by the staff member's address" do
    imported = registration_for(create(:participant, email: admin.email))

    link_guardian(imported)

    expect(flash[:alert]).to include("another admin has to link a guardian")
    expect(imported.guardians).to be_empty
  end

  it "leaves other people's registrations, other admins and global admins to it" do
    other = create(:guardian_participant_event, participant_event: registration_for(create(:participant)))
    edit_guardian(other)
    expect(other.guardian.reload.email).to eq("new@example.com")

    colleague = create(:user)
    create(:event_role_assignment, event: event, user: colleague, role: :event_admin)
    sign_in colleague
    edit_guardian(link)
    expect(guardian.reload.email).to eq("new@example.com")

    admin.update!(global_role: "global_admin")
    sign_in admin.reload
    link_guardian(registration)
    expect(registration.guardians.reload.count).to eq(2)
    patch approve_admin_event_registration_change_request_path(event, change_request(registration))
    expect(registration.reload.registration_change_requests.sole).to be_approved
  end
end
