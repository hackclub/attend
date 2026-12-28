require "rails_helper"

# A guardian sharing the participant's email address is a single inbox wearing
# two hats: the minor receives their own guardian invite, can open the portal,
# and can consent on their own behalf. Every surface that can write either
# address has to refuse the collision.
RSpec.describe "Guardian and participant email collisions", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, travel_enabled: false, accommodation_enabled: false) }

  describe "participant onboarding" do
    let(:user) { create(:user) }
    let(:participant) do
      create(:participant, user: user, email: user.email, date_of_birth: 15.years.ago.to_date)
    end
    let(:participant_event) do
      create(:participant_event, participant: participant, event: event,
        status: :in_progress, onboarding_step: 99)
    end

    before do
      participant_event
      sign_in user
    end

    def submit_guardian(email:, autosave: false, first_name: "Alex")
      params = {
        guardian_first_name: first_name,
        guardian_last_name: "Guardian",
        guardian_email: email,
        guardian_phone: "+12025559876",
        guardian_relationship: "Parent"
      }
      params[:autosave] = "true" if autosave

      patch onboarding_step_path(step: "guardian", event_id: event.id), params: params
    end

    it "refuses a guardian email that matches the participant's" do
      expect { submit_guardian(email: participant.email.upcase) }
        .not_to change(Guardian, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(flash[:alert])
        .to eq("Guardian email address cannot be the same as the participant's email address.")
    end

    it "does not quietly create the guardian on autosave either" do
      expect { submit_guardian(email: participant.email, autosave: true) }
        .not_to change(Guardian, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include(
        "success" => false,
        "errors" => [ "Guardian email address cannot be the same as the participant's email address." ]
      )
    end

    it "keeps the email from the participant's Hack Club account, on save and autosave" do
      profile = { legal_first_name: "Casey", legal_last_name: participant.legal_last_name,
                  email: "someone.else@example.com", tshirt_size: "M" }

      patch onboarding_step_path(step: "profile", event_id: event.id), params: { participant: profile, autosave: "true" }
      expect(response).to have_http_status(:ok)
      expect(participant.reload).to have_attributes(legal_first_name: "Casey", email: user.email)

      patch onboarding_step_path(step: "profile", event_id: event.id), params: { participant: profile }
      expect(participant.reload).to have_attributes(tshirt_size: "M", email: user.email)
    end

    it "accepts a different guardian email" do
      expect { submit_guardian(email: "parent@example.com") }
        .to change(Guardian, :count).by(1)

      expect(participant_event.guardian_participant_events.count).to eq(1)
    end

    it "refuses an autosaved email change when a shared guardian link has issued access" do
      guardian = create(:guardian, email: "guardian-before@example.com")
      create(:guardian_participant_event, :never_sent, guardian: guardian, participant_event: participant_event)
      create(:guardian_participant_event, guardian: guardian)

      submit_guardian(email: "guardian-after@example.com", autosave: true)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["errors"])
        .to include(a_string_including("ask event staff for help"))
      expect(guardian.reload.email).to eq("guardian-before@example.com")
    end

    it "refuses an autosaved email change after an invite was used even if its send stamp was cleared" do
      guardian = create(:guardian, email: "guardian-before@example.com")
      gpe = create(:guardian_participant_event, :never_sent, guardian: guardian, participant_event: participant_event)
      gpe.update!(invite_last_used_at: 1.hour.ago)

      submit_guardian(email: "guardian-after@example.com", autosave: true)

      expect(response).to have_http_status(:unprocessable_content)
      expect(guardian.reload.email).to eq("guardian-before@example.com")
    end

    it "refuses an autosaved email change after consent was recorded" do
      guardian = create(:guardian, email: "guardian-before@example.com")
      gpe = create(:guardian_participant_event, :never_sent, guardian: guardian, participant_event: participant_event)
      create(:consent, :signed, participant_event: participant_event, guardian_participant_event: gpe)

      submit_guardian(email: "guardian-after@example.com", autosave: true)

      expect(response).to have_http_status(:unprocessable_content)
      expect(guardian.reload.email).to eq("guardian-before@example.com")
    end

    it "still autosaves non-email edits after guardian access was issued" do
      guardian = create(:guardian, legal_first_name: "Before", email: "guardian@example.com")
      create(:guardian_participant_event, guardian: guardian, participant_event: participant_event)

      submit_guardian(email: guardian.email, autosave: true, first_name: "After")

      expect(response).to have_http_status(:ok)
      expect(guardian.reload.legal_first_name).to eq("After")
    end

    it "allows an initial unsigned guardian draft to correct its email" do
      guardian = create(:guardian, email: "guardian-before@example.com")
      create(:guardian_participant_event, :never_sent, guardian: guardian, participant_event: participant_event)

      submit_guardian(email: "guardian-after@example.com", autosave: true)

      expect(response).to have_http_status(:ok)
      expect(guardian.reload.email).to eq("guardian-after@example.com")
    end
  end

  describe "admin linking a guardian" do
    let(:admin) do
      User.create!(email: "admin-guardian-email@example.com", name: "Admin", global_role: "global_admin")
    end
    let(:participant_event) { create(:participant_event, event: event) }

    before { sign_in admin }

    it "rejects a guardian whose email is the participant's" do
      expect {
        post link_guardian_admin_event_participant_path(event.slug, participant_event),
          params: {
            guardian_email: participant_event.participant.email.upcase,
            guardian_first_name: "Alex",
            guardian_last_name: "Guardian",
            guardian_relationship: "Parent"
          }
      }.not_to change(GuardianParticipantEvent, :count)

      expect(flash[:alert])
        .to eq("Guardian email cannot be the same as the participant's email address.")
    end

    it "reuses a guardian typed in another case instead of adding a second row" do
      existing = create(:guardian, email: "casey.parent@example.com")
      create(:guardian_participant_event, guardian: existing, participant_event: create(:participant_event, event: event))

      expect {
        post link_guardian_admin_event_participant_path(event.slug, participant_event),
          params: {
            guardian_email: "Casey.Parent@Example.com",
            guardian_first_name: "Alex",
            guardian_last_name: "Guardian",
            guardian_relationship: "Parent"
          }
      }.to not_change(Guardian, :count).and change(GuardianParticipantEvent, :count).by(1)

      expect(participant_event.guardians).to contain_exactly(existing)
    end

    it "rejects it on the guardian edit form too" do
      gpe = create(:guardian_participant_event, participant_event: participant_event)

      patch admin_event_participant_guardian_path(event.slug, participant_event, gpe),
        params: { guardian: {
          legal_first_name: gpe.guardian.legal_first_name,
          legal_last_name: gpe.guardian.legal_last_name,
          email: participant_event.participant.email
        } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(gpe.guardian.reload.email).not_to eq(participant_event.participant.email)
    end
  end

  describe "admin correcting a guardian's email" do
    let(:admin) do
      User.create!(email: "admin-guardian-fix@example.com", name: "Admin", global_role: "global_admin")
    end
    let(:participant_event) { create(:participant_event, event: event) }

    before { sign_in admin }

    it "revokes the portal link that went to the old address" do
      gpe = create(:guardian_participant_event, participant_event: participant_event, invite_token_sent_at: 1.day.ago)
      old_token = gpe.generate_invite_token!
      gpe.update!(invite_last_used_at: 1.hour.ago)

      patch admin_event_participant_guardian_path(event.slug, participant_event, gpe),
        params: { guardian: {
          legal_first_name: gpe.guardian.legal_first_name,
          legal_last_name: gpe.guardian.legal_last_name,
          email: "corrected-guardian@example.com"
        } }

      expect(gpe.guardian.reload.email).to eq("corrected-guardian@example.com")
      expect { GuardianParticipantEvent.find_by_invite_token!(old_token) }.to raise_error(ActiveRecord::RecordNotFound)
    end
  end

  describe "the guardian portal" do
    let(:participant_event) { create(:participant_event, event: event) }
    let(:gpe) { create(:guardian_participant_event, participant_event: participant_event) }
    let(:token) { gpe.generate_invite_token! }

    it "refuses a guardian email change onto the participant's address" do
      patch guardian_portal_update_step_path(token: token, step: "details"),
        params: {
          guardian: {
            legal_first_name: "Alex",
            legal_last_name: "Guardian",
            email: participant_event.participant.email,
            phone: "+12025559876"
          },
          relationship: "Parent"
        }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(flash[:alert]).to include("cannot be the same as the participant's email address")
      expect(gpe.guardian.reload.email).not_to eq(participant_event.participant.email)
    end

    it "leaves the participant's email alone, saving the rest" do
      participant = participant_event.participant
      email = participant.email

      patch guardian_portal_update_step_path(token: token, step: "participant_info"),
        params: { participant: { email: "somewhere.else@example.com", preferred_name: "Ignored", pronouns: "they/them" } }

      expect(participant.reload).to have_attributes(email: email, pronouns: "they/them")
    end
  end
end
