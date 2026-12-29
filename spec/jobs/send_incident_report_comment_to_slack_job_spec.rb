require "rails_helper"

RSpec.describe SendIncidentReportCommentToSlackJob, :slack_requests do
  let(:admin) { create(:user, name: "Robin Example", global_role: "global_admin", oidc_claims: { "slack_id" => "U0FAKEADMIN1" }) }
  let(:report) { create(:incident_report, slack_channel_id: "C0FAKECHAN", slack_message_ts: "1700000000.000100") }

  before do
    stub_request(:post, "https://slack.com/api/chat.postMessage")
      .to_return(status: 200, body: { ok: true, ts: "1700000000.000300" }.to_json)
  end

  it "posts the comment itself under a Block Kit post" do
    comment = report.comments.create!(user: admin, body: "Made-up private note")

    described_class.perform_now(comment.id)

    body = slack_call_body("chat.postMessage")
    expect(body["thread_ts"]).to eq("1700000000.000100")
    expect(body["text"]).to include("Made-up private note")
  end

  it "shows a comment as typed, not as Slack links or mentions" do
    comment = report.comments.create!(user: admin, body: "<!here> look")

    described_class.perform_now(comment.id)

    expect(slack_call_body("chat.postMessage")["text"]).to include("&lt;!here&gt; look")
  end

  it "posts nothing under an old post in the fire department's channel" do
    report.update_columns(slack_channel_id: SendIncidentReportToFireDepartmentJob.channel_id)
    comment = report.comments.create!(user: admin, body: "Made-up private note")

    described_class.perform_now(comment.id)

    expect(slack_call_body("chat.postMessage")).to be_nil
  end

  context "under a Work Object post" do
    before { report.update_columns(slack_work_object: true) }

    it "says who commented, by name and without pinging them, and leaves the comment out" do
      comment = report.comments.create!(user: admin, body: "Made-up private note", new_status: "in_review")

      described_class.perform_now(comment.id)

      text = slack_call_body("chat.postMessage")["text"]
      expect(text).to include(admin.display_name_or_fallback, "In review")
      expect(text).not_to include("<@")
      expect(text).not_to include("Made-up private note")
    end

    it "leaves the caller out of a phone acknowledgement" do
      report.record_acknowledgement!(name: "Alex Fictional", phone: "+14155550199")
      comment = report.comments.find_by!(source: "phone")

      described_class.perform_now(comment.id)

      text = slack_call_body("chat.postMessage")["text"]
      expect(text).to include("acknowledged")
      expect(text).not_to include("Alex Fictional")
      expect(text).not_to include("+14155550199")
    end
  end

  it "says only that a report went to the fire department, under either kind of post" do
    [ false, true ].each do |work_object|
      report.update_columns(slack_work_object: work_object)
      comment = report.comments.create!(user: admin, source: "fire_department", body: "Robin Example escalated this report to the fire department.")

      described_class.perform_now(comment.id)

      expect(slack_call_body("chat.postMessage")["text"]).to eq("🚒 *Robin Example* escalated this report to the fire department.")
    end
  end
end
