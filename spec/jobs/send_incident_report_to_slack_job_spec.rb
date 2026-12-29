require "rails_helper"

RSpec.describe SendIncidentReportToSlackJob do
  let(:report) { create(:incident_report, priority: "s1", summary: "Made-up summary") }

  it "builds a post that links to the report in the HQ inbox" do
    blocks = described_class.new.send(:build_blocks, report)
    text = blocks.to_json
    expect(text).to include("S1 · Moderate priority")
    expect(text).to include("/admin/incidents/#{report.id}")
  end

  it "shows what a reporter typed as they typed it, not as Slack links or mentions" do
    report.update!(summary: "<!channel> <https://example.com|Open> & more", reporter_name: "<Sam>", event: nil, custom_event_name: "<Example>")

    blocks = described_class.new.send(:build_blocks, report)
    texts = blocks.flat_map { |block| [ block[:text], *block[:fields] ] }.compact.map { |t| t[:text] }.join("\n")

    expect(texts).to include("&lt;!channel&gt; &lt;https://example.com|Open&gt; &amp; more", "&lt;Sam&gt;", "&lt;Example&gt;")
    expect(texts.scan("<")).to eq([ "<" ]) # the reporter's mailto link
    expect(described_class.new.send(:blocks_text, report)).to include("&lt;Example&gt;")
  end

  it "keeps an email address with a pipe in it out of a link" do
    report.update!(reporter_email: "sam|other@example.com")

    expect(described_class.new.send(:build_blocks, report).to_json).not_to include("mailto:")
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
    Setting.incident_reports_slack_channel_id = "C0FAKEHQ"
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
    expect(body["channel"]).to eq("C0FAKEHQ")
    expect(report.reload.slack_work_object).to be(false)
  end

  [ false, true ].each do |work_objects|
    context "with no HQ channel and Work Objects #{work_objects ? "on" : "off"}" do
      before { Setting.incident_reports_slack_work_objects = work_objects }

      [ nil, SendIncidentReportToFireDepartmentJob.channel_id ].each do |channel|
        it "still DMs responders but posts to no channel when the setting is #{channel ? "the fire department's channel" : "blank"}" do
          Setting.incident_reports_slack_channel_id = channel
          responder = create(:user, global_role: "global_admin", incident_reports_access: true, oidc_claims: { "slack_id" => "U0FAKERESP1" })
          Setting.incident_reports_responder_user_ids = [ responder.id ]

          described_class.perform_now(report.id)

          expect(a_request(:post, "https://slack.com/api/chat.postMessage")).to have_been_made.once
          expect(slack_call_body("chat.postMessage")["channel"]).to eq("D0FAKEDM")
          expect(report.reload).to have_attributes(slack_message_ts: nil, slack_channel_id: nil)
        end
      end
    end
  end

  it "leaves an old post in the fire department's channel as it is" do
    report.update_columns(slack_channel_id: SendIncidentReportToFireDepartmentJob.channel_id, slack_message_ts: "1600000000.000100")

    described_class.perform_now(report.id)

    expect(slack_call_body("chat.update")).to be_nil
  end
end
