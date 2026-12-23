require "rails_helper"

# Onboarding hands an unclaimed participant to the account whose email it
# carries, so changing that email decides who gets the record.
RSpec.describe "Changing a participant's email", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:participant) { create(:participant, email: "before@example.com", user: nil) }
  let!(:participant_event) { create(:participant_event, participant: participant, event: event, status: :invited) }

  def staff(role, on: event)
    create(:user).tap { |user| create(:event_role_assignment, user: user, event: on, role: role) }
  end

  def strip_details!
    participant.update!(date_of_birth: nil, phone: nil)
  end

  shared_examples "who may change it" do
    it "refuses once the person has an account" do
      participant.update!(user: create(:user, email: "before@example.com"))

      change_email(staff(:event_admin))

      expect(participant.reload.email).to eq("before@example.com")
      expect(feedback).to include("signed in with Hack Club")
    end

    it "lets the account's own email be put back" do
      participant.update!(user: create(:user, email: "after@example.com"))

      change_email(staff(:event_admin))

      expect(participant.reload.email).to eq("after@example.com")
    end

    # The address being replaced was typed in, so an invitation sent to it
    # belongs to whoever really has it.
    it "leaves invitations to the replaced address alone when the account's email is put back" do
      participant.update!(user: create(:user, email: "after@example.com"))
      invitation = create(:invitation, event: event, email: "before@example.com", sent_at: 1.day.ago)

      change_email(staff(:event_admin))

      expect(participant.reload.email).to eq("after@example.com")
      expect(invitation.reload.email).to eq("before@example.com")
    end

    it "takes an unclaimed person's invitation along to a corrected email" do
      invitation = create(:invitation, event: event, email: "before@example.com", sent_at: 1.day.ago)

      change_email(staff(:event_admin))

      expect(invitation.reload.email).to eq("after@example.com")
    end

    it "refuses when they are registered for an event the caller doesn't run" do
      strip_details!
      create(:participant_event, participant: participant, event: create(:event), status: :withdrawn)

      change_email(staff(:event_admin))

      expect(participant.reload.email).to eq("before@example.com")
      expect(feedback).to include("events you don")
    end

    it "lets an event admin correct an unclaimed person's email" do
      change_email(staff(:event_admin))

      expect(participant.reload.email).to eq("after@example.com")
    end

    it "keeps ops and limited staff from redirecting a record that has details on it" do
      %w[ops limited].each do |role|
        change_email(staff(role))

        expect(participant.reload.email).to eq("before@example.com")
        expect(feedback).to include("event admin")
      end

      strip_details!
      Medical.create!(participant_event: participant_event, medical_conditions: "Asthma")
      change_email(staff("limited"))
      expect(participant.reload.email).to eq("before@example.com")
    end

    it "lets ops and limited staff correct a typo while nothing is on file" do
      strip_details!

      change_email(staff("limited"))

      expect(participant.reload.email).to eq("after@example.com")
    end

    it "lets a global admin change it" do
      participant.update!(user: create(:user, email: "before@example.com"))

      change_email(create(:user, global_role: :global_admin))

      expect(participant.reload.email).to eq("after@example.com")
    end
  end

  describe "on the admin edit form" do
    def change_email(user)
      sign_in user
      patch admin_event_participant_path(event.slug, participant_event),
        params: { participant: { preferred_name: "Edited", email: "after@example.com" } }
    end

    def feedback = CGI.unescapeHTML(response.body)

    include_examples "who may change it"

    it "still saves other fields for someone with an account" do
      participant.update!(user: create(:user, email: "before@example.com"))
      sign_in staff(:event_admin)

      patch admin_event_participant_path(event.slug, participant_event),
        params: { participant: { preferred_name: "Edited", email: "before@example.com" } }

      expect(response).to redirect_to(admin_event_participant_path(event, participant_event))
      expect(participant.reload.preferred_name).to eq("Edited")
    end

    it "lets a series member correct it on the series' events" do
      series = create(:event_series)
      event.update!(event_series: series)
      member = staff(:event_admin)
      create(:series_role_assignment, user: member, event_series: series)
      create(:participant_event, participant: participant, event: create(:event, event_series: series))

      change_email(member)

      expect(participant.reload.email).to eq("after@example.com")
    end
  end

  describe "through the API" do
    def change_email(user)
      update_with("Authorization" => "Bearer #{MobileToken.generate_for(user).token}")
    end

    def update_with(headers)
      patch "/api/v1/events/#{event.id}/participants/#{participant_event.id}",
        params: { participant: { email: "after@example.com" } }, headers: headers, as: :json
    end

    def feedback = response.parsed_body["error"]

    include_examples "who may change it"

    describe "with an event API key" do
      let(:key_headers) { { "Authorization" => "Bearer #{EventApiToken.generate_for(event, user: nil, name: "Integration").token}" } }

      it "refuses to redirect a record that has an account or details on it" do
        update_with(key_headers)
        expect(response).to have_http_status(:unprocessable_entity)

        strip_details!
        participant.update!(user: create(:user, email: "before@example.com"))
        update_with(key_headers)
        expect(response).to have_http_status(:unprocessable_entity)

        expect(participant.reload.email).to eq("before@example.com")
      end

      it "corrects a typo in an invitation nothing else is known about" do
        strip_details!

        update_with(key_headers)

        expect(response).to have_http_status(:ok)
        expect(participant.reload.email).to eq("after@example.com")
      end
    end
  end

  describe "through the MCP tool" do
    def change_email(user, within: nil)
      toolbox = ParticipantsToolbox.new(params: { "participant_id" => participant.id, "email" => "after@example.com" })
      allow(toolbox).to receive_messages(current_user: user, permitted_event_ids: within, authorize!: true)
      allow(toolbox).to receive(:render)
      allow(toolbox).to receive(:render_error) { |message| @refusal = message }
      catch(:halt) { toolbox.update }
    end

    def feedback = @refusal

    include_examples "who may change it"

    it "holds a global admin's connection to the events it was scoped to" do
      create(:participant_event, participant: participant, event: create(:event))

      change_email(create(:user, global_role: :global_admin), within: [ event.id ])

      expect(participant.reload.email).to eq("before@example.com")
    end
  end
end
