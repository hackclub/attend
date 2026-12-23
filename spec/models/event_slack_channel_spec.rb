require "rails_helper"

RSpec.describe Event, "Slack channel", type: :model do
  let(:event) { create(:event) }

  it "accepts a channel ID and tidies what was pasted" do
    event.update!(slack_channel_id: " c0event1\n")

    expect(event.slack_channel_id).to eq("C0EVENT1")
    expect(event.slack_channel_for_invites).to eq("C0EVENT1")
  end

  it "refuses anything that isn't a channel ID" do
    [ "D0PERSON", "#general", "C1,C2" ].each do |value|
      expect(event.tap { |e| e.slack_channel_id = value }).not_to be_valid
    end
  end

  it "refuses every channel Attend uses itself" do
    Setting.admin_help_slack_channel_id = "C0HELP"
    Setting.org_support_slack_channel_id = "C0SUPPORT"
    Setting.incident_reports_slack_channel_id = "C0REPORTS"
    create(:incident_report).update_columns(slack_channel_id: "C0OLDREPORTS")

    [ "C0HELP", "C0SUPPORT", "C0REPORTS", "C0OLDREPORTS", SendIncidentToSlackJob::CONDUCT_CHANNEL_ID ].each do |id|
      expect(event.tap { |e| e.slack_channel_id = id }).not_to be_valid, id
    end
  end

  it "stops inviting to a saved channel that is one of Attend's own, without blocking other edits" do
    event.update_columns(slack_channel_id: SendIncidentToSlackJob::CONDUCT_CHANNEL_ID)

    expect(event.slack_channel_for_invites).to be_nil
    expect(event.update(name: "Renamed")).to be(true)
  end
end
