require "rails_helper"

RSpec.describe SendIncidentReportToSlackJob do
  let(:report) { create(:incident_report, priority: "s1", summary: "Made-up summary") }

  it "builds a post that links to the report in the HQ inbox" do
    blocks = described_class.new.send(:build_blocks, report)
    text = blocks.to_json
    expect(text).to include("S1 · Moderate priority")
    expect(text).to include("/admin/incidents/#{report.id}")
  end
end

RSpec.describe SendIncidentReportToSlackJob, "as a Slack Work Object", :slack_requests do
  let(:event) { create(:event, name: "Made-up Hackathon") }
  let(:report) do
    create(:incident_report, event: event, priority: "s1", incident_type: "other",
      reporter_name: "Sam Fictional", reporter_email: "sam-fictional@example.com", reporter_phone: "+14155550150",
      summary: "Made-up summary", details: "Made-up details")
  end
  let(:private_values) { [ "Sam Fictional", "sam-fictional@example.com", "+14155550150", "Made-up summary", "Made-up details" ] }

  before do
    stub_request(:post, %r{\Ahttps://slack\.com/api/}).to_return(
      status: 200, body: { ok: true, ts: "1700000000.000200", channel: { id: "D0FAKEDM" } }.to_json
    )
  end

  context "when the setting is on" do
    before { Setting.incident_reports_slack_work_objects = true }

    it "posts a card with triage details only and remembers it's a Work Object" do
      described_class.perform_now(report.id)

      body = slack_call_body("chat.postMessage")
      expect(body).not_to have_key("blocks")
      entity = body.dig("metadata", "entities", 0)
      expect(entity).to include("entity_type" => "slack#/entities/incident", "is_refreshable" => false,
        "external_ref" => { "id" => report.id, "type" => "incident_report" })
      expect(entity["url"]).to end_with("/admin/incidents/#{report.id}")
      expect(body.to_json).to include("Made-up Hackathon", "S1 · Moderate priority")
      private_values.each { |value| expect(body.to_json).not_to include(value) }

      expect(report.reload).to have_attributes(slack_work_object: true, slack_message_ts: "1700000000.000200")
    end

    it "sends responders the same card" do
      responder = create(:user, global_role: "global_admin", incident_reports_access: true, oidc_claims: { "slack_id" => "U0FAKERESP1" })
      Setting.incident_reports_responder_user_ids = [ responder.id ]

      described_class.perform_now(report.id)

      dm = slack_call_body("chat.postMessage")
      expect(dm["channel"]).to eq("D0FAKEDM")
      expect(dm.dig("metadata", "entities", 0, "external_ref", "id")).to eq(report.id)
      private_values.each { |value| expect(dm.to_json).not_to include(value) }
    end

    it "updates an earlier Block Kit post with blocks, not a card" do
      report.update_columns(slack_channel_id: "C0FAKECHAN", slack_message_ts: "1600000000.000100")

      described_class.perform_now(report.id)

      body = slack_call_body("chat.update")
      expect(body["blocks"]).to be_present
      expect(body).not_to have_key("metadata")
    end
  end

  it "updates a Work Object post with a card, even with the setting off" do
    report.update_columns(slack_channel_id: "C0FAKECHAN", slack_message_ts: "1600000000.000100", slack_work_object: true)

    described_class.perform_now(report.id)

    body = slack_call_body("chat.update")
    expect(body).not_to have_key("blocks")
    expect(body.dig("metadata", "entities", 0, "external_ref", "id")).to eq(report.id)
    private_values.each { |value| expect(body.to_json).not_to include(value) }
  end

  it "posts the Block Kit summary while the setting is off" do
    described_class.perform_now(report.id)

    body = slack_call_body("chat.postMessage")
    expect(body["blocks"]).to be_present
    expect(body).not_to have_key("metadata")
    expect(report.reload.slack_work_object).to be(false)
  end
end
