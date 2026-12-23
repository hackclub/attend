require "rails_helper"

# The profile is one record for every event. A registration someone already
# submitted rests on the name and birthday in it, so filling in another event's
# registration can't change them.
RSpec.describe "Onboarding with a registration submitted for another event", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { create(:user) }
  let(:birthday) { 16.years.ago.to_date }
  let(:participant) { create(:participant, user: user, legal_first_name: "Robin", date_of_birth: birthday, tshirt_size: "m") }
  let(:submitted_event) { create(:event) }
  let!(:submitted) do
    create(:participant_event, participant: participant, event: submitted_event, status: :awaiting_guardian,
      code_of_conduct_accepted_at: 1.day.ago)
  end
  let!(:guardian_link) { create(:guardian_participant_event, participant_event: submitted) }
  let(:event) { create(:event) }
  let!(:participant_event) do
    create(:participant_event, participant: participant, event: event, onboarding_intro_seen_at: Time.current)
  end
  let(:profile_path) { onboarding_step_path(step: "profile", event_id: event.id) }
  let(:changes) { { legal_first_name: "Alex", date_of_birth: 18.years.ago.to_date.iso8601, preferred_name: "Rob", tshirt_size: "l" } }

  before { sign_in user }

  def expect_identity_kept
    expect(participant.reload).to have_attributes(legal_first_name: "Robin", date_of_birth: birthday, preferred_name: "Rob")
    expect(submitted.reload).to be_requires_guardian
    expect(submitted.guardian_participant_events).to contain_exactly(guardian_link)
  end

  it "saves the rest of the profile but not a new name or birthday" do
    patch profile_path, params: { participant: changes }

    expect_identity_kept
    expect(participant_event.reload.onboarding_step).to eq(1)
  end

  it "applies the same lock on autosave" do
    patch profile_path, params: { autosave: "true", participant: changes }

    expect_identity_kept
  end

  it "shows the locked fields and where to ask for a correction" do
    get profile_path

    document = Nokogiri::HTML(response.body)
    %w[legal_first_name legal_last_name date_of_birth].each do |field|
      expect(document.at_css("input[name='participant[#{field}]']")["disabled"]).to be_present
    end
    expect(document.at_css("[data-testid='identity-locked'] a")["href"])
      .to eq(edit_dashboard_event_correction_path(participant_event, section: "contact"))
  end

  it "applies to a guardian's link for the other event too" do
    token = create(:guardian_participant_event, participant_event: participant_event).generate_invite_token!

    patch guardian_portal_update_step_path(token: token, step: "participant_info"), params: {
      participant: changes.except(:preferred_name).merge(phone: "+12025550177"),
      medical: { section_response: "nothing_to_add" },
      dietary: { section_response: "nothing_to_add" },
      accessibility: { section_response: "nothing_to_add" }
    }

    expect(participant.reload).to have_attributes(legal_first_name: "Robin", date_of_birth: birthday, phone: "+12025550177")
    expect(submitted.reload).to be_requires_guardian
  end

  it "still lets them fill in a name that was never given" do
    participant.update_columns(legal_last_name: Participant::NAME_PLACEHOLDER)

    patch profile_path, params: { participant: { legal_last_name: "Example", tshirt_size: "m" } }

    expect(participant.reload.legal_last_name).to eq("Example")
  end

  it "leaves the profile open when the other event is over or was never submitted" do
    submitted_event.update_columns(starts_at: 2.weeks.ago, ends_at: 1.week.ago)
    patch profile_path, params: { participant: changes }
    expect(participant.reload).to have_attributes(legal_first_name: "Alex")

    submitted_event.update_columns(starts_at: 1.week.from_now, ends_at: 2.weeks.from_now)
    submitted.update_columns(code_of_conduct_accepted_at: nil)
    patch profile_path, params: { participant: changes.merge(legal_first_name: "Sam") }
    expect(participant.reload).to have_attributes(legal_first_name: "Sam")
  end

  describe "the freedoms an adult is given" do
    let(:participant) { create(:participant, user: user, date_of_birth: 18.years.ago.to_date - 1.month) }
    let!(:submitted) { create(:participant_event, participant: participant, event: submitted_event) }
    let!(:guardian_link) { nil }
    let(:safeguarding_info) { SafeguardingInfo.create!(participant_event: submitted) }

    it "are taken back when their birthday turns out to be a minor's" do
      expect(safeguarding_info).to have_attributes(can_leave_unaccompanied: true, freedom_waiver_granted: true)

      Participant.find(participant.id).update!(date_of_birth: birthday)

      expect(safeguarding_info.reload).to have_attributes(can_leave_unaccompanied: false, freedom_waiver_granted: false)
    end

    it "stand when a guardian signed a freedom waiver" do
      safeguarding_info
      create(:consent, :freedom_waiver, :signed, participant_event: submitted)

      Participant.find(participant.id).update!(date_of_birth: birthday)

      expect(safeguarding_info.reload.freedom_waiver_granted).to be(true)
    end
  end
end
