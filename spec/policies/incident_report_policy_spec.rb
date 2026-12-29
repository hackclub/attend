require "rails_helper"

RSpec.describe IncidentReportPolicy do
  let(:report) { create(:incident_report) }

  it "lets global admins picked for incident reports in" do
    policy = described_class.new(build(:user, global_role: "global_admin", incident_reports_access: true), report)
    expect(policy.index?).to be(true)
    expect(policy.show?).to be(true)
    expect(policy.comment?).to be(true)
    expect(policy.manage_settings?).to be(true)
  end

  it "keeps everyone else out, including the event's own organizers" do
    organizer = create(:user)
    EventRoleAssignment.create!(user: organizer, event: report.event, role: "event_admin")
    policy = described_class.new(organizer, report)
    expect(policy.index?).to be(false)
    expect(policy.show?).to be(false)
    expect(policy.comment?).to be(false)
    expect(described_class::Scope.new(organizer, IncidentReport).resolve).to be_empty
  end

  it "keeps out global admins who weren't picked for incident reports" do
    admin = create(:user, global_role: "global_admin")
    policy = described_class.new(admin, report)
    expect(policy.index?).to be(false)
    expect(policy.show?).to be(false)
    expect(policy.comment?).to be(false)
    expect(policy.manage_settings?).to be(false)
    expect(policy.escalate_to_fire_department?).to be(false)
    expect(described_class::Scope.new(admin, IncidentReport).resolve).to be_empty
  end

  it "never lets the global read-only role in, whatever the flag says" do
    viewer = build(:user, global_role: "read_only", incident_reports_access: true)
    policy = described_class.new(viewer, report)
    expect(policy.index?).to be(false)
    expect(policy.show?).to be(false)
  end
end
