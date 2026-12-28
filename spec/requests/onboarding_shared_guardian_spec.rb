require "rails_helper"

# One Guardian row serves every registration that names it, so onboarding may
# only rewrite a row that belongs to this registration alone.
RSpec.describe "Onboarding and shared guardian rows", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, travel_enabled: false, accommodation_enabled: false) }
  let(:guardian) { create(:guardian, legal_first_name: "Grace", email: "grace@example.com", phone: "+12025550100") }
  let!(:other_link) { create(:guardian_participant_event, guardian: guardian, participant_event: create(:participant_event, event: event)) }

  let(:user) { create(:user) }
  let(:participant_event) do
    participant = create(:participant, user: user, email: user.email, date_of_birth: 15.years.ago.to_date)
    create(:participant_event, participant: participant, event: event, status: :in_progress, onboarding_step: 99)
  end

  before do
    participant_event
    sign_in user
  end

  def submit_guardian(email: guardian.email, phone: "+12025550100", autosave: false)
    params = {
      guardian_first_name: "Grace", guardian_last_name: guardian.legal_last_name,
      guardian_email: email, guardian_phone: phone, guardian_relationship: "Parent"
    }
    params[:autosave] = "true" if autosave

    patch onboarding_step_path(step: "guardian", event_id: event.id), params: params
  end

  it "refuses to link with details that differ from the row on file" do
    submit_guardian(phone: "+12025550199")

    expect(response).to have_http_status(:unprocessable_entity)
    expect(flash[:alert]).to include("couldn't save these guardian details")
    expect(guardian.reload.phone).to eq("+12025550100")
    expect(participant_event.guardian_participant_events).to be_empty
  end

  it "asks for the phone number of a guardian Attend doesn't know too when autosaving" do
    submit_guardian(email: "someone.new@example.com", phone: "", autosave: true)

    expect(response).to have_http_status(:unprocessable_content)
    expect(response.parsed_body["errors"]).to eq([ "Please enter your guardian's phone number." ])
    expect(Guardian.find_by(email: "someone.new@example.com")).to be_nil

    submit_guardian(phone: "", autosave: true)

    expect(response.parsed_body["errors"]).to eq([ "Please enter your guardian's phone number." ])
  end

  it "asks for the phone number rather than linking without one" do
    submit_guardian(phone: "")

    expect(response).to have_http_status(:unprocessable_entity)
    expect(flash[:alert]).to include("guardian's phone number")
    expect(participant_event.guardian_participant_events).to be_empty

    submit_guardian(phone: "", autosave: true)

    expect(response).to have_http_status(:unprocessable_content)
    expect(participant_event.guardian_participant_events).to be_empty
  end

  it "keeps a shared guardian's number off the participant's own pages" do
    create(:guardian_participant_event, :never_sent, guardian: guardian, participant_event: participant_event)

    [
      onboarding_step_path(step: "guardian", event_id: event.id),
      onboarding_step_path(step: "review", event_id: event.id),
      dashboard_event_path(participant_event)
    ].each do |path|
      get path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("ending in 00")
      expect(response.body).not_to include("2025550100")
    end
  end

  it "saves the step again without the number once the guardian is linked" do
    link = create(:guardian_participant_event, :never_sent, guardian: guardian, participant_event: participant_event)

    submit_guardian(phone: "")

    expect(response).to have_http_status(:redirect)
    expect(link.reload.relationship).to eq("Parent")
    expect(guardian.reload.phone).to eq("+12025550100")
  end

  it "applies the same rule on autosave" do
    submit_guardian(phone: "+12025550199", autosave: true)

    expect(response).to have_http_status(:unprocessable_content)
    expect(guardian.reload.phone).to eq("+12025550100")
  end

  it "links a sibling whose details match without touching the row" do
    expect { submit_guardian(email: "GRACE@example.com") }
      .to change { participant_event.guardian_participant_events.count }.by(1)
      .and not_change { guardian.reload.updated_at }
  end

  context "when the guardian has an older row from another event" do
    let(:older_phone) { "+12025550111" }
    let!(:older_guardian) do
      create(:guardian, legal_first_name: "Grace", legal_last_name: guardian.legal_last_name,
        email: "grace@example.com", phone: older_phone, created_at: 1.year.ago).tap do |older|
        create(:guardian_participant_event, guardian: older, participant_event: create(:participant_event, event: create(:event)))
      end
    end

    it "links the row whose details match, on submit and on autosave" do
      [ false, true ].each do |autosave|
        participant_event.guardian_participant_events.destroy_all

        expect { submit_guardian(autosave: autosave) }.not_to change(Guardian, :count)

        expect(participant_event.guardian_participant_events.reload.map(&:guardian)).to eq([ guardian ])
        expect(older_guardian.reload.phone).to eq("+12025550111")
      end
    end

    it "links the other event's row when that is the one that matches" do
      submit_guardian(phone: "+12025550111")

      expect(participant_event.guardian_participant_events.reload.map(&:guardian)).to eq([ older_guardian ])
    end

    it "gives the same answer as ever when neither row matches" do
      [ false, true ].each do |autosave|
        expect { submit_guardian(phone: "+12025550199", autosave: autosave) }.not_to change(Guardian, :count)

        expect(response).to have_http_status(:unprocessable_entity)
        message = autosave ? response.parsed_body["errors"].sole : flash[:alert]
        expect(message).to eq(OnboardingController::SHARED_GUARDIAN_MISMATCH_MESSAGE)
        expect(participant_event.guardian_participant_events.reload).to be_empty
      end
    end

    context "with the same details" do
      let(:older_phone) { guardian.phone }

      it "links this event's row" do
        submit_guardian

        expect(participant_event.guardian_participant_events.reload.map(&:guardian)).to eq([ guardian ])
      end
    end
  end

  it "does not rewrite a shared row that is already linked" do
    create(:guardian_participant_event, :never_sent, guardian: guardian, participant_event: participant_event)

    submit_guardian(email: "grace.new@example.com", phone: "+12025550199")

    expect(response).to have_http_status(:unprocessable_entity)
    expect(guardian.reload.slice(:email, :phone)).to eq("email" => "grace@example.com", "phone" => "+12025550100")
  end

  it "locks the email on submit once access was issued, not only on autosave" do
    own = create(:guardian, email: "own@example.com")
    create(:guardian_participant_event, guardian: own, participant_event: participant_event)

    submit_guardian(email: "moved@example.com")

    expect(response).to have_http_status(:unprocessable_entity)
    expect(own.reload.email).to eq("own@example.com")
  end
end
