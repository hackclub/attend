require "rails_helper"

RSpec.describe "Registration corrections", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:participant) { create(:participant, preferred_name: "Before") }
  let(:owner) { create(:user) }
  let(:participant_event) { create(:participant_event, event: event, participant: participant, status: :complete) }

  before do
    participant.update!(user: owner)
    sign_in owner
  end

  it "updates routine contact details without reopening registration" do
    staff = create(:user)
    create(:event_role_assignment, event: event, user: staff, role: :event_admin)

    expect {
    patch dashboard_event_correction_path(participant_event, section: "contact"), params: {
      participant: { preferred_name: "After", pronouns: "they/them", email: participant.email,
                     phone: "+12025550123", tshirt_size: "M", address_line_1: "1 Main St",
                     city: "London", state: "London", postal_code: "E1 1AA", country_of_residence: "GB" }
    }
    }.to have_enqueued_mail(RegistrationCorrectionMailer, :staff_notification)

    expect(response).to redirect_to(dashboard_event_path(participant_event))
    expect(participant.reload.preferred_name).to eq("After")
    expect(participant_event.reload).to be_complete
    expect(participant.versions.last.whodunnit).to eq(owner.id.to_s)
  end

  it "keeps the email from the participant's Hack Club account" do
    email = participant.email

    patch dashboard_event_correction_path(participant_event, section: "contact"), params: {
      participant: { preferred_name: "After", email: "someone.else@example.com" }
    }

    expect(participant.reload).to have_attributes(preferred_name: "After", email: email)

    get edit_dashboard_event_correction_path(participant_event, section: "contact")
    expect(Nokogiri::HTML(response.body).at_css("[name='participant[email]']")).to have_attribute("disabled")
  end

  it "creates an identity request without changing signed identity" do
    staff = create(:user)
    create(:event_role_assignment, event: event, user: staff, role: :event_admin)

    expect {
      post dashboard_event_registration_change_requests_path(participant_event), params: {
        registration_change_request: {
          kind: "signed_identity",
          requested_changes: { legal_first_name: "Corrected", date_of_birth: "2008-01-02" },
          requester_note: "The spelling is wrong"
        }
      }
    }.to change(RegistrationChangeRequest, :count).by(1)
      .and have_enqueued_mail(RegistrationCorrectionMailer, :staff_notification)

    request_record = RegistrationChangeRequest.last
    expect(request_record).to be_pending
    expect(request_record.requested_changes["legal_first_name"]).to eq("Corrected")
    expect(participant.reload.legal_first_name).not_to eq("Corrected")
  end

  it "creates a support request that carries no field changes" do
    staff = create(:user)
    create(:event_role_assignment, event: event, user: staff, role: :event_admin)

    expect {
      post dashboard_event_registration_change_requests_path(participant_event), params: {
        registration_change_request: {
          kind: "support",
          staff_audience: "event_admin",
          requester_note: "I need to talk to someone"
        }
      }
    }.to change(RegistrationChangeRequest, :count).by(1)

    expect(response).to redirect_to(dashboard_event_path(participant_event))
    expect(RegistrationChangeRequest.last.requested_changes).to eq({})
  end

  it "does not let another attendee open the correction form" do
    other = create(:user)
    other_participant = create(:participant, user: other)
    create(:participant_event, event: event, participant: other_participant)
    sign_in other

    get edit_dashboard_event_correction_path(participant_event, section: "contact")

    expect(response).to have_http_status(:not_found)
  end

  it "renders and updates the complete accessibility field set" do
    participant_event.create_medical!
    participant_event.create_dietary!(diet_type: :omnivore)
    participant_event.create_accessibility!

    get edit_dashboard_event_correction_path(participant_event, section: "health")

    expect(response).to have_http_status(:ok)
    expect(response.body).to include('name="accessibility[has_adhd]"')
    expect(response.body).to include('name="accessibility[uses_wheelchair]"')
    expect(response.body).to include('name="accessibility[needs_captioning]"')

    patch dashboard_event_correction_path(participant_event, section: "health"), params: {
      accessibility: {
        has_adhd: "1",
        uses_wheelchair: "1",
        needs_captioning: "1",
        light_sensitivity: "1",
        religious_practices: "Daily prayer",
        unavailable_times: "Friday afternoon"
      },
      medical: {
        allergy_severity: "severe",
        emergency_action_plan: "Call emergency services",
        additional_notes: "Carry spare medication"
      }
    }

    expect(response).to redirect_to(dashboard_event_path(participant_event))
    accessibility = participant_event.accessibility.reload
    expect(accessibility).to be_has_adhd
    expect(accessibility).to be_uses_wheelchair
    expect(accessibility).to be_needs_captioning
    expect(accessibility).to be_light_sensitivity
    expect(accessibility.religious_practices).to eq("Daily prayer")
    expect(accessibility.unavailable_times).to eq("Friday afternoon")
    expect(participant_event.medical.reload).to have_attributes(
      allergy_severity: "severe", emergency_action_plan: "Call emergency services",
      additional_notes: "Carry spare medication"
    )
  end

  describe "guardian requests against the guardian on file" do
    let(:guardian) do
      create(:guardian, legal_first_name: "Robin", legal_last_name: "Testparent",
        email: "robin.testparent@example.com", phone: "+61412345678")
    end

    before do
      participant.update!(date_of_birth: 15.years.ago)
      create(:guardian_participant_event, participant_event: participant_event, guardian: guardian,
        is_primary_guardian: true, relationship: "Parent")
    end

    def submit_guardian(**changes)
      post dashboard_event_registration_change_requests_path(participant_event), params: {
        registration_change_request: {
          kind: "guardian",
          requested_changes: {
            legal_first_name: "Robin", legal_last_name: "Testparent",
            email: "robin.testparent@example.com", phone: "+61412345678", relationship: "Parent"
          }.merge(changes)
        }
      }
    end

    it "stores a national-format phone in E.164 using the guardian's country" do
      expect {
        submit_guardian(email: "robin.t@example.com", phone: "0498 765 432")
      }.to change(RegistrationChangeRequest, :count).by(1)

      expect(RegistrationChangeRequest.last.requested_changes["phone"]).to eq("+61498765432")
    end

    it "turns away a phone number it can't read instead of queueing an unapprovable request" do
      expect {
        submit_guardian(email: "robin.t@example.com", phone: "12345")
      }.not_to change(RegistrationChangeRequest, :count)

      expect(flash[:alert]).to include("country code")
    end

    it "doesn't queue a request that matches the guardian on file" do
      expect {
        submit_guardian(phone: "0412 345 678")
      }.not_to change(RegistrationChangeRequest, :count)

      expect(response).to redirect_to(dashboard_event_path(participant_event))
      expect(flash[:notice]).to include("already match")
    end
  end

  it "doesn't queue an identity request that matches the details on file" do
    participant.update!(legal_first_name: "Alex", legal_last_name: "Testperson", date_of_birth: Date.new(2010, 3, 4))

    expect {
      post dashboard_event_registration_change_requests_path(participant_event), params: {
        registration_change_request: {
          kind: "signed_identity",
          requested_changes: { legal_first_name: "Alex ", legal_last_name: "Testperson", date_of_birth: "2010-03-04" }
        }
      }
    }.not_to change(RegistrationChangeRequest, :count)

    expect(flash[:notice]).to include("already match")
  end

  it "rejects guardian replacement requests for an adult registration" do
    participant_event
    participant.update!(date_of_birth: 25.years.ago)

    expect {
      post dashboard_event_registration_change_requests_path(participant_event), params: {
        registration_change_request: {
          kind: "guardian",
          requested_changes: {
            legal_first_name: "New",
            legal_last_name: "Guardian",
            email: "new-guardian@example.com",
            phone: "+12025550995",
            relationship: "Parent"
          }
        }
      }
    }.not_to change(RegistrationChangeRequest, :count)

    expect(response).to redirect_to(dashboard_event_path(participant_event))
  end

  it "does not show an ineligible guardian replacement action on the dashboard" do
    participant_event
    participant.update!(date_of_birth: 25.years.ago)

    get dashboard_event_path(participant_event)

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("Parent or guardian")
    expect(response.body).not_to include(edit_dashboard_event_correction_path(participant_event, section: :guardian))
  end

  context "while the event is holding the participant's onboarding invitation" do
    let(:event) { create(:event, onboarding_invites_held: true) }
    let(:participant_event) { create(:participant_event, event: event, participant: participant, status: :invited) }

    before do
      create(:event_role_assignment, event: event, user: create(:user), role: :event_admin)
      Invitation.issue!(event: event, email: participant.email, participant: participant)
    end

    it "hides the corrections section on the dashboard" do
      get dashboard_event_path(participant_event)

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(edit_dashboard_event_correction_path(participant_event, section: :contact))
    end

    it "does not open the correction form" do
      get edit_dashboard_event_correction_path(participant_event, section: "contact")

      expect(response).to redirect_to(dashboard_event_path(participant_event))
    end

    it "does not apply a direct edit or email staff" do
      expect {
        patch dashboard_event_correction_path(participant_event, section: "contact"), params: {
          participant: { preferred_name: "After" }
        }
      }.not_to have_enqueued_mail(RegistrationCorrectionMailer, :staff_notification)

      expect(response).to redirect_to(dashboard_event_path(participant_event))
      expect(participant.reload.preferred_name).to eq("Before")
    end

    it "does not accept a change request" do
      expect {
        post dashboard_event_registration_change_requests_path(participant_event), params: {
          registration_change_request: {
            kind: "signed_identity",
            requested_changes: { legal_first_name: "Corrected" }
          }
        }
      }.not_to change(RegistrationChangeRequest, :count)

      expect(response).to redirect_to(dashboard_event_path(participant_event))
    end

    it "opens corrections once the participant's invitation has been sent" do
      event.invitations.for_email(participant.email).first.mark_sent!

      get edit_dashboard_event_correction_path(participant_event, section: "contact")

      expect(response).to have_http_status(:ok)
    end
  end

  it "lets a participant add health details over a saved nothing to add" do
    participant_event.create_medical!(section_response: :nothing_to_add)
    participant_event.create_dietary!(section_response: :nothing_to_add)
    participant_event.create_accessibility!(section_response: :nothing_to_add)

    patch dashboard_event_correction_path(participant_event, section: "health"), params: {
      medical: { has_anaphylaxis_risk: "1", requires_refrigeration: "0" },
      dietary: { diet_type: "vegan" },
      accessibility: { uses_wheelchair: "1" }
    }

    expect(response).to redirect_to(dashboard_event_path(participant_event))
    expect(participant_event.medical.reload).to have_attributes(has_anaphylaxis_risk: true, section_response: "details")
    expect(participant_event.dietary.reload).to have_attributes(diet_type: "vegan", section_response: "details")
    expect(participant_event.accessibility.reload).to have_attributes(uses_wheelchair: true, section_response: "details")
  end
end
