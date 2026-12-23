require "rails_helper"

RSpec.describe MedicalPolicy, type: :policy do
  let(:event) { create(:event) }
  let(:participant_event) { create(:participant_event, event: event) }
  let(:medical) { participant_event.medical || participant_event.build_medical }

  def staff(role)
    create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: role) }
  end

  it "shows ops only the trimmed view, and doesn't let them edit" do
    policy = described_class.new(staff("ops"), medical)

    expect(policy.show?).to be(true)
    expect(policy.show_full_details?).to be(false)
    expect(policy.update?).to be(false)
  end

  it "treats a member of the event's series as an event admin" do
    series = create(:event_series)
    event.update!(event_series: series)
    member = create(:user)
    create(:series_role_assignment, user: member, event_series: series)

    policy = described_class.new(member, medical)

    expect(policy.show_full_details?).to be(true)
    expect(policy.update?).to be(true)
  end

  it "gives nothing to a member of another series" do
    member = create(:user)
    create(:series_role_assignment, user: member, event_series: create(:event_series))

    expect(described_class.new(member, medical).show?).to be_falsey
  end
end
