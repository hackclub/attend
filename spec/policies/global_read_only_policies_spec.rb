require "rails_helper"

RSpec.describe "Policies for the global read-only role" do
  let(:user) { create(:user, global_role: "read_only") }
  let(:event) { create(:event) }

  before { Current.event = event }
  after { Current.event = nil }

  it "scopes events to all of them" do
    other = create(:event)

    expect(EventPolicy::Scope.new(user, Event).resolve).to include(event, other)
  end

  it "can show but not update an event" do
    policy = EventPolicy.new(user, event)

    expect(policy.show?).to be(true)
    expect(policy.update?).to be(false)
  end

  it "reads the incident log but cannot file into it" do
    policy = IncidentPolicy.new(user, Incident.new(event: event))

    expect(policy.index?).to be(true)
    expect(policy.create?).to be(false)
  end

  it "cannot write notes" do
    expect(NotePolicy.new(user, Note.new(event: event)).create?).to be(false)
  end

  it "keeps a writable role it holds on an event" do
    create(:event_role_assignment, user: user, event: event, role: "ops")

    expect(EventPolicy.new(user, event).update?).to be(true)
    expect(IncidentPolicy.new(user, Incident.new(event: event)).create?).to be(true)
    expect(NotePolicy.new(user, Note.new(event: event)).create?).to be(true)
  end

  it "reports read_only as its role on any event" do
    expect(user.role_for_event(event)).to eq("read_only")
    expect(user.event_roles_for(event)).to eq([ "read_only" ])
  end
end
