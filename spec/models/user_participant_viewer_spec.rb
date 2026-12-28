require "rails_helper"

RSpec.describe User, "seeing an event's participants" do
  let(:event) { create(:event) }

  def staff(role)
    create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: role) }
  end

  User::PARTICIPANT_VIEWER_ROLES.each do |role|
    it "lets #{role} staff in, on that event only" do
      user = staff(role)
      other = create(:event)

      expect(user.can_view_participants?(event)).to be(true)
      expect(user.can_view_participants?(other)).to be(false)
      expect(user.participant_viewer_events).to contain_exactly(event)
    end
  end

  it "keeps read-only staff out, though they can open the event" do
    user = staff("read_only")

    expect(user.can_access_event?(event)).to be(true)
    expect(user.can_view_participants?(event)).to be(false)
    expect(user.participant_viewer_events).to be_empty
  end

  it "keeps global read-only staff out" do
    user = create(:user, global_role: "read_only")

    expect(user.can_view_participants?(event)).to be(false)
    expect(user.participant_viewer_events).to be_empty
  end

  it "covers every event in a series the user belongs to" do
    series = create(:event_series)
    event.update!(event_series: series)
    user = create(:user)
    create(:series_role_assignment, user: user, event_series: series)

    expect(user.can_view_participants?(event)).to be(true)
    expect(user.participant_viewer_events).to contain_exactly(event)
  end
end
