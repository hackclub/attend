require "rails_helper"

# The page Slack sends someone to when it can't match their Slack account to
# an Attend account. It explains; it never links anything.
RSpec.describe "Slack link check", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:slack_id) { "U0FAKEADMIN1" }
  let(:token) { SlackWorkObjects::Viewer.link_verifier.generate(slack_id, expires_in: 1.day, purpose: :slack_link) }
  let(:admin) { create(:user, global_role: "global_admin", oidc_claims: { "slack_id" => slack_id }) }

  it "asks a signed-out visitor to sign in and comes back afterwards" do
    get slack_link_path(token: token)

    expect(response).to have_http_status(:unauthorized)
    expect(response.body).to include("Continue with Hack Club")
    expect(session["user_return_to"]).to eq(slack_link_path(token: token))
  end

  it "confirms a global admin whose Hack Club account is linked to that Slack account" do
    sign_in admin

    get slack_link_path(token: token)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("You're all set")
  end

  it "explains a different Slack account without linking it" do
    other = create(:user, global_role: "global_admin", oidc_claims: { "slack_id" => "U0FAKEOTHER2" })
    sign_in other

    expect {
      get slack_link_path(token: token)
    }.not_to change { other.reload.verified_slack_id }

    expect(response.body).to include("isn't the one your Hack Club account is linked to")
    expect(response.body).to include("Refresh from my Hack Club account")
  end

  it "explains when Attend has no Slack account for them yet" do
    sign_in create(:user, global_role: "global_admin")

    get slack_link_path(token: token)

    expect(response.body).to include("doesn't know which Slack account")
  end

  it "says a linked account that isn't a global admin can't open reports" do
    sign_in create(:user, oidc_claims: { "slack_id" => slack_id })

    get slack_link_path(token: token)

    expect(response.body).to include("can't open reports to HQ")
  end

  it "turns away a tampered token" do
    sign_in admin

    get slack_link_path(token: "#{token}x")

    expect(response.body).to include("expired or isn't valid")
  end
end
