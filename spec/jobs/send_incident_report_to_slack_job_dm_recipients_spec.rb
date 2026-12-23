require "rails_helper"

# The DM carries the reporter's name, email, phone and the summary, so it must
# only reach Slack accounts Hack Club Auth vouches for, never a member ID that
# someone typed into their Attend profile.
RSpec.describe SendIncidentReportToSlackJob, "DM recipients" do
  let(:report) { create(:incident_report) }
  let(:slack_api) { "https://slack.com/api" }

  before do
    stub_request(:post, "#{slack_api}/chat.postMessage")
      .to_return(status: 200, body: { ok: true, ts: "1700000000.000100" }.to_json)
    stub_request(:post, "#{slack_api}/conversations.open")
      .to_return(status: 200, body: { ok: true, channel: { id: "D0FAKEDM" } }.to_json)
  end

  def responder(name, vouched_slack_id: nil, profile_slack_id: nil, incident_reports_access: true)
    create(:user,
      name: name,
      global_role: "global_admin", incident_reports_access: incident_reports_access,
      oidc_claims: ({ "slack_id" => vouched_slack_id } if vouched_slack_id),
      slack_user_id: profile_slack_id)
  end

  def dm_opened_for(slack_id)
    a_request(:post, "#{slack_api}/conversations.open").with(body: hash_including("users" => slack_id))
  end

  it "skips a responder whose only Slack ID is the one typed into their profile" do
    user = responder("Fake Override Only", profile_slack_id: "U0FAKESTRANGER")
    Setting.incident_reports_responder_user_ids = [ user.id ]

    described_class.perform_now(report.id)

    expect(a_request(:post, "#{slack_api}/conversations.open")).not_to have_been_made
    expect(Setting.incident_reports_slack_dm_user_id_list).to eq([])
  end

  it "DMs a responder at the Slack ID Hack Club Auth vouches for" do
    user = responder("Fake Linked Responder", vouched_slack_id: "U0FAKEVOUCHED")
    Setting.incident_reports_responder_user_ids = [ user.id ]

    described_class.perform_now(report.id)

    expect(dm_opened_for("U0FAKEVOUCHED")).to have_been_made.once
    expect(a_request(:post, "#{slack_api}/chat.postMessage").with(body: hash_including("channel" => "D0FAKEDM")))
      .to have_been_made.once
  end

  it "ignores a profile override that names someone else when a vouched-for ID exists" do
    user = responder("Fake Both Responder", vouched_slack_id: "U0FAKEVOUCHED", profile_slack_id: "U0FAKESTRANGER")
    Setting.incident_reports_responder_user_ids = [ user.id ]

    described_class.perform_now(report.id)

    expect(dm_opened_for("U0FAKEVOUCHED")).to have_been_made.once
    expect(dm_opened_for("U0FAKESTRANGER")).not_to have_been_made
  end

  it "skips a responder who has lost incident report access" do
    user = responder("Fake Former Responder", vouched_slack_id: "U0FAKEVOUCHED", incident_reports_access: false)
    Setting.incident_reports_responder_user_ids = [ user.id ]

    described_class.perform_now(report.id)

    expect(a_request(:post, "#{slack_api}/conversations.open")).not_to have_been_made
    expect(Setting.incident_reports_notify_email_list).to eq([])
  end
end
