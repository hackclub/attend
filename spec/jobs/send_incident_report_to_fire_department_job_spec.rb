require "rails_helper"

RSpec.describe SendIncidentReportToFireDepartmentJob, :slack_requests do
  let(:event) { create(:event, name: "Example Camp") }
  let(:admin) { create(:user, name: "Robin Example", global_role: "global_admin", oidc_claims: { "slack_id" => "U0FAKEADMIN1" }) }

  before do
    stub_request(:post, "https://slack.com/api/chat.postMessage")
      .to_return(status: 200, body: { ok: true, ts: "1700000000.000500" }.to_json)
  end

  def escalate(report)
    report.update_columns(fire_department_escalated_at: Time.current, fire_department_escalated_by_id: admin.id)
  end

  it "posts a public-form report as a short card, without the reporter's details" do
    report = create(:incident_report, event: event, summary: "Made-up summary", reporter_phone: "+14155550123")
    escalate(report)

    described_class.perform_now(report.id)

    body = slack_call_body("chat.postMessage")
    expect(body["channel"]).to eq(SendIncidentToSlackJob::CONDUCT_CHANNEL_ID)
    expect(body["text"]).to include("Made-up summary", "Example Camp")
    expect(body["blocks"].last.to_json).to include("U0FAKEADMIN1")
    expect(body.to_json).not_to include("+14155550123", report.reporter_email)
    expect(report.reload.fire_department_slack_ts).to eq("1700000000.000500")
  end

  it "shows a summary as typed, not as Slack links or mentions" do
    report = create(:incident_report, event: event, summary: "<!channel> <https://example.com|Open>")
    escalate(report)

    described_class.perform_now(report.id)

    body = slack_call_body("chat.postMessage")
    expect(body["text"]).to include("&lt;!channel&gt;")
    expect(body["blocks"].to_s).to include("&lt;https://example.com|Open&gt;")
    expect([ body["text"], body["blocks"].to_s ].join).not_to include("<!channel>", "<https://example.com")
  end

  it "posts a report filed from an incident log as that log entry, so the thread follows the incident" do
    incident = create(:incident, event: event, category: "medical", summary: "Made-up log entry",
      participant_events: [ create(:participant_event, event: event) ], helping_staff: [ admin ])
    report = create(:incident_report, event: event, incident: incident)
    escalate(report)

    described_class.perform_now(report.id)

    body = slack_call_body("chat.postMessage")
    expect(body["text"]).to include("Medical Incident", "Made-up log entry")
    expect(incident.reload.slack_message_ts).to eq("1700000000.000500")
    expect(report.reload.fire_department_slack_ts).to eq("1700000000.000500")
  end

  it "does nothing once posted" do
    report = create(:incident_report, event: event, fire_department_slack_ts: "1700000000.000100")

    described_class.perform_now(report.id)

    expect(WebMock).not_to have_requested(:post, "https://slack.com/api/chat.postMessage")
  end
end
