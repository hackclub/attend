require "rails_helper"

# How much of a medical record each role gets in the admin: event admins and
# safeguarding leads read and edit all of it, limited staff read all of it, and
# ops stop at allergies, dietary needs and practical access arrangements.
RSpec.describe "Admin participant medical access", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:participant_event) { create(:participant_event, event: event) }
  let(:clinical_details) { [ "Example condition", "Example tablets", "Example action plan", "Example clinical note" ] }

  before do
    participant_event.create_medical!(allergies: "Peanuts", medical_conditions: "Example condition",
      medications: "Example tablets", emergency_action_plan: "Example action plan",
      additional_notes: "Example clinical note")
    participant_event.create_dietary!(diet_type: "vegan", intolerances: "Lactose")
    participant_event.create_accessibility!(step_free_required: true, has_adhd: true,
      neurodivergent_notes: "Example learning note")
  end

  def sign_in_as(role)
    user = create(:user)
    create(:event_role_assignment, user: user, event: event, role: role)
    sign_in user
    user
  end

  def patch_medical
    patch medical_admin_event_participant_path(event, participant_event), params: { medical: { medications: "Changed" } }
  end

  describe "the medical tab" do
    it "shows ops the trimmed view, with nothing to edit" do
      sign_in_as("ops")

      get medical_admin_event_participant_path(event, participant_event)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Peanuts", "Vegan", "Lactose", "Step-free access required")
      expect(response.body).not_to include(*clinical_details)
      expect(response.body).not_to include("ADHD", "Example learning note", "Save all information")
    end

    it "shows limited staff the full record, with nothing to edit" do
      sign_in_as("limited")

      get medical_admin_event_participant_path(event, participant_event)

      expect(response.body).to include("Peanuts", *clinical_details, "ADHD", "Example learning note")
      expect(response.body).not_to include("Save all information")
    end

    it "keeps the form for event admins and safeguarding leads" do
      %w[event_admin safeguarding_lead].each do |role|
        sign_in_as(role)

        get medical_admin_event_participant_path(event, participant_event)

        expect(response.body).to include(*clinical_details, "Save all information"), role
      end
    end

    it "keeps the form for a member of the event's series" do
      event.update!(event_series: create(:event_series))
      member = create(:user)
      create(:series_role_assignment, user: member, event_series: event.event_series)
      sign_in member

      get medical_admin_event_participant_path(event, participant_event)

      expect(response.body).to include(*clinical_details, "Save all information")
    end
  end

  describe "saving the record" do
    it "is refused for ops and limited staff" do
      %w[ops limited].each do |role|
        sign_in_as(role)
        patch_medical

        expect(flash[:alert]).to eq("You are not authorized to perform this action."), role
        expect(participant_event.medical.reload.medications).to eq("Example tablets"), role
      end
    end

    it "still works for a safeguarding lead" do
      sign_in_as("safeguarding_lead")
      patch_medical

      expect(participant_event.medical.reload.medications).to eq("Changed")
    end
  end

  describe "the participants table" do
    it "leaves conditions and medications out for ops" do
      sign_in_as("ops")

      get table_admin_event_participants_path(event)

      expect(response.body).to include("Peanuts", 'data-column="allergies"')
      expect(response.body).not_to include("Example condition", "Example tablets",
        'data-column="medical"', 'data-column="medications"')
    end

    it "keeps them for limited staff" do
      sign_in_as("limited")

      get table_admin_event_participants_path(event)

      expect(response.body).to include("Example condition", "Example tablets")
    end

    it "doesn't count a learning difference as an access need for ops" do
      participant_event.accessibility.update!(step_free_required: false)

      sign_in_as("ops")
      get table_admin_event_participants_path(event)
      expect(response.body).not_to include("Has accessibility needs")

      sign_in_as("limited")
      get table_admin_event_participants_path(event)
      expect(response.body).to include("Has accessibility needs")
    end
  end

  describe "the change history" do
    it "stops at the trimmed view for ops" do
      sign_in_as("ops")

      get history_admin_event_participant_path(event, participant_event)

      expect(response.body).to include("Peanuts")
      expect(response.body).not_to include(*clinical_details, "Example learning note", "Has adhd")
    end

    it "is complete for a safeguarding lead" do
      sign_in_as("safeguarding_lead")

      get history_admin_event_participant_path(event, participant_event)

      expect(response.body).to include("Peanuts", *clinical_details, "Example learning note")
    end
  end
end
