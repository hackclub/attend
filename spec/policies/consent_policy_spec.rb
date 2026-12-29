require "rails_helper"

RSpec.describe ConsentPolicy::Scope, type: :policy do
  let(:event) { create(:event) }
  let!(:consent) { create(:consent, participant_event: create(:participant_event, event: event)) }

  around { |example| Current.set(event: event) { example.run } }

  def listed_for(role)
    user = create(:event_role_assignment, event: event, role: role).user
    described_class.new(user, Consent).resolve
  end

  it "lists an event's consents for staff who see its participants, not for read-only staff" do
    expect(listed_for("ops")).to include(consent)
    expect(listed_for("read_only")).to be_empty
  end
end
