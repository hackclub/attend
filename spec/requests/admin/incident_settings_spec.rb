require "rails_helper"

RSpec.describe "Admin::IncidentSettings", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:admin) do
    create(:user, name: "Fake Linked Admin", global_role: "global_admin", oidc_claims: { "slack_id" => "U0FAKEADMIN" })
  end

  before do
    create(:user, name: "Fake Override Admin", global_role: "global_admin", slack_user_id: "U0FAKESTRANGER")
    sign_in admin
  end

  def responder_row(name)
    Nokogiri::HTML(response.body).css("tbody tr").find { |row| row.text.include?(name) }
  end

  def slack_badge(row)
    row.css(".cs-badge").find { |badge| badge.text.strip == "Slack" }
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
