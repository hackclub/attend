require "rails_helper"

# A participant's legal name and birthday are one record for every event, and
# the birthday decides whether a guardian has to sign at each of them.
RSpec.describe "Changing a participant's legal name or birthday", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:elsewhere) { create(:event, name: "Another Event") }
  let(:birthday) { Date.new(2011, 6, 1) }
  let(:participant) { create(:participant, legal_first_name: "Robin", date_of_birth: birthday) }
  let!(:participant_event) { create(:participant_event, participant: participant, event: event) }
  let!(:other_registration) { create(:participant_event, participant: participant, event: elsewhere, status: :complete) }
  let(:event_admin) { create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: :event_admin) } }

  shared_examples "who may change them" do
    it "refuses when they are registered for an upcoming event the caller doesn't run" do
      change(event_admin, legal_first_name: "Rob")
      expect(feedback).to include("events you don")

      change(event_admin, date_of_birth: "2009-06-01", preferred_name: "Bobbin")
      expect(feedback).to include("events you don")

      expect(participant.reload).to have_attributes(legal_first_name: "Robin", date_of_birth: birthday, preferred_name: nil)
    end

    it "still lets the caller edit everything else, and fill in what's missing" do
      participant.update!(date_of_birth: nil)

      change(event_admin, legal_first_name: "Robin", preferred_name: "Bobbin", date_of_birth: "2011-06-01")

      expect(participant.reload).to have_attributes(preferred_name: "Bobbin", date_of_birth: birthday)
    end

    it "lets someone who runs every upcoming event they're going to change them" do
      create(:event_role_assignment, user: event_admin, event: elsewhere, role: :event_admin)
      change(event_admin, legal_first_name: "Rob")
      expect(participant.reload.legal_first_name).to eq("Rob")
    end

    it "doesn't count events that are over or that they aren't going to" do
      other_registration.update_columns(status: "withdrawn")
      change(event_admin, legal_first_name: "Rob")
      expect(participant.reload.legal_first_name).to eq("Rob")

      other_registration.update_columns(status: "complete")
      elsewhere.update_columns(starts_at: 3.days.ago, ends_at: 1.day.ago)
      change(event_admin, legal_first_name: "Robert")
      expect(participant.reload.legal_first_name).to eq("Robert")
    end

    it "refuses to change the caller's own, but still fills in what's missing" do
      other_registration.destroy!
      participant.update!(user: event_admin)

      change(event_admin, date_of_birth: "2001-06-01")
      expect(feedback).to include("another admin has to do it")
      change(event_admin, legal_first_name: "Rob")
      expect(feedback).to include("another admin has to do it")
      expect(participant.reload).to have_attributes(legal_first_name: "Robin", date_of_birth: birthday)

      participant.update!(date_of_birth: nil)
      change(event_admin, date_of_birth: "2011-06-01", preferred_name: "Bobbin")
      expect(participant.reload).to have_attributes(preferred_name: "Bobbin", date_of_birth: birthday)
    end

    it "knows the caller's own registration by the email on file, not one sent along with the change" do
      other_registration.destroy!
      participant.update!(email: event_admin.email)

      change(event_admin, date_of_birth: "2001-06-01", email: "someone@example.com")

      expect(feedback).to include("another admin has to do it")
      expect(participant.reload).to have_attributes(date_of_birth: birthday, email: event_admin.email)
    end

    it "lets a global admin change them" do
      change(create(:user, global_role: :global_admin), date_of_birth: "2010-06-01")

      expect(participant.reload.date_of_birth).to eq(Date.new(2010, 6, 1))
    end
  end

  describe "on the admin edit form" do
    def change(user, **attributes)
      sign_in user
      patch admin_event_participant_path(event.slug, participant_event), params: { participant: attributes }
    end

    def feedback = CGI.unescapeHTML(response.body)

    include_examples "who may change them"
  end

  describe "through the API" do
    def change(user, **attributes)
      update_with({ "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }, attributes)
    end

    def update_with(headers, attributes)
      patch "/api/v1/events/#{event.id}/participants/#{participant_event.id}",
        params: { participant: attributes }, headers: headers, as: :json
    end

    def feedback = response.parsed_body["error"]

    include_examples "who may change them"

    it "holds an event's API key to that event" do
      key = EventApiToken.generate_for(event, user: nil, name: "Integration").token

      update_with({ "Authorization" => "Bearer #{key}" }, { date_of_birth: "2009-06-01" })

      expect(response).to have_http_status(:unprocessable_entity)
      expect(participant.reload.date_of_birth).to eq(birthday)
    end
  end

  describe "through the MCP tool" do
    def change(user, within: nil, **attributes)
      toolbox = ParticipantsToolbox.new(params: { "participant_id" => participant.id }.merge(attributes.stringify_keys))
      allow(toolbox).to receive_messages(current_user: user, permitted_event_ids: within, authorize!: true)
      allow(toolbox).to receive(:render)
      allow(toolbox).to receive(:render_error) { |message| @refusal = message }
      catch(:halt) { toolbox.update }
    end

    def feedback = @refusal

    include_examples "who may change them"
  end
end
