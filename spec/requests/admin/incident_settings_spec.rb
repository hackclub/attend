require "rails_helper"

RSpec.describe "Admin incident report settings", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:global_admin) { create(:user, global_role: "global_admin") }

  before { sign_in global_admin }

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
end
