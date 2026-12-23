require "rails_helper"

RSpec.describe MedicalToolbox do
  # Tool actions need an OAuth-authenticated Toolchest dispatch, so this drives
  # the toolbox directly with current_user stubbed.
  let(:user) { create(:user) }
  let(:participant_event) { create(:participant_event) }

  # Other toolbox specs leave Current.user pointing at a rolled-back user.
  before { Current.reset }
  after { Current.reset }

  it "flags anaphylaxis risk over a saved nothing to add" do
    participant_event.create_medical!(section_response: :nothing_to_add)

    toolbox = described_class.new(params: {
      "participant_event_id" => participant_event.id, "has_anaphylaxis_risk" => true
    })
    allow(toolbox).to receive(:current_user).and_return(user)
    allow(toolbox).to receive(:authorize!).and_return(true)
    allow(toolbox).to receive(:render)
    toolbox.update

    expect(participant_event.medical.reload).to have_attributes(has_anaphylaxis_risk: true, section_response: "details")
  end

  describe "who may update" do
    def update_as(role)
      create(:event_role_assignment, user: user, event: participant_event.event, role: role)
      toolbox = described_class.new(params: {
        "participant_event_id" => participant_event.id, "allergies" => "Peanuts"
      })
      rendered = nil
      allow(toolbox).to receive(:current_user).and_return(user)
      allow(toolbox).to receive(:render) { |json:| rendered = json }
      toolbox.update
      rendered
    end

    before { participant_event.create_medical!(medications: "Example tablets") }

    it "refuses ops and limited staff, who can only read" do
      %w[ops limited].each do |role|
        expect { update_as(role) }.to raise_error(Pundit::NotAuthorizedError), role
        expect(participant_event.medical.reload.allergies).to be_blank
      end
    end

    it "lets a safeguarding lead update and answers with the full record" do
      expect(update_as("safeguarding_lead")).to match(medical: hash_including(allergies: "Peanuts", medications: "Example tablets"))
    end
  end
end
