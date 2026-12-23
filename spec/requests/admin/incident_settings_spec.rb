require "rails_helper"

RSpec.describe "Admin incident report settings", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:global_admin) do
    create(:user, name: "Fake Linked Admin", global_role: "global_admin", incident_reports_access: true, oidc_claims: { "slack_id" => "U0FAKEADMIN" })
  end

  before do
    create(:user, name: "Fake Override Admin", global_role: "global_admin", incident_reports_access: true, slack_user_id: "U0FAKESTRANGER")
    sign_in global_admin
  end

  def responder_row(name)
    Nokogiri::HTML(response.body).css("tbody tr").find { |row| row.text.include?(name) }
  end

  def slack_badge(row)
    row.css(".cs-badge").find { |badge| badge.text.strip == "Slack" }
  end

  it "shows the Work Object switch, off by default" do
    get admin_incident_report_settings_path

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Post reports as Slack Work Objects")
    expect(Setting.incident_reports_slack_work_objects?).to be(false)
  end

  it "turns Work Object posts on and off" do
    patch admin_incident_report_settings_path, params: { incident_reports_slack_work_objects: "1" }
    expect(Setting.incident_reports_slack_work_objects?).to be(true)

    patch admin_incident_report_settings_path, params: { incident_reports_slack_work_objects: "0" }
    expect(Setting.incident_reports_slack_work_objects?).to be(false)
  end

  it "warns while no channel gets the reports, and says which one does once it's set" do
    get admin_incident_report_settings_path
    expect(response.body).to include("Reports aren&#39;t posted to a Slack channel").or include("Reports aren't posted to a Slack channel")

    patch admin_incident_report_settings_path, params: { incident_reports_slack_channel_id: "C0FAKEHQ" }
    follow_redirect!
    expect(response.body).to include("C0FAKEHQ")
    expect(response.body).not_to include("posted to a Slack channel</p>")
  end

  it "won't take the fire department's channel" do
    Setting.incident_reports_slack_channel_id = "C0FAKEHQ"

    patch admin_incident_report_settings_path,
      params: { incident_reports_slack_channel_id: SendIncidentReportToFireDepartmentJob.channel_id }

    expect(flash[:alert]).to include("fire department's Slack channel")
    expect(Setting.incident_reports_slack_channel_id).to eq("C0FAKEHQ")
  end

  it "only lights the Slack badge for a Slack account linked through Hack Club Auth" do
    get admin_incident_report_settings_path

    linked = responder_row("Fake Linked Admin")
    override_only = responder_row("Fake Override Admin")

    expect(slack_badge(linked)["class"]).to include("cs-badge-green")
    expect(linked.text).not_to include("No Slack DM")

    expect(slack_badge(override_only)["class"]).not_to include("cs-badge-green")
    expect(override_only.text).to include("No Slack DM until they link Slack on their Hack Club account and sign in to Attend again")
  end
end
