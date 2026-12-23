require "rails_helper"

RSpec.describe "Dashboard badge link settings", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { create(:user, oidc_claims: { "slack_id" => "U01ABCDEF" }) }
  let!(:participant) { create(:participant, user: user) }

  before { sign_in user }

  describe "GET /dashboard/profile" do
    it "shows the badge link and its current target" do
      create(:badge_redirect, slack_id: "U01ABCDEF", url: "https://example.com/grace", user: user)

      get dashboard_profile_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Badge link")
      expect(response.body).to include("https://badge.hackclub.com/t/U01ABCDEF")
      expect(response.body).to include("https://example.com/grace")
    end

    it "offers the form before anything has been set" do
      get dashboard_profile_path

      expect(response.body).to include("https://badge.hackclub.com/t/U01ABCDEF")
      expect(response.body).to include("Not set")
    end

    it "asks for a Slack link instead when the account has no Slack ID" do
      user.update!(oidc_claims: {})

      get dashboard_profile_path

      expect(response.body).to include("Badge links are keyed to your Slack account")
    end
  end

  describe "PATCH /dashboard/badge_redirect" do
    it "creates the redirect on first save" do
      patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "example.com/grace" } }

      expect(response).to redirect_to(dashboard_profile_path(anchor: "badge-link"))
      badge_redirect = BadgeRedirect.for_slack_id("U01ABCDEF")
      expect(badge_redirect.url).to eq("https://example.com/grace")
      expect(badge_redirect.user).to eq(user)
    end

    it "updates an existing redirect, including one imported without an owner" do
      badge_redirect = create(:badge_redirect, slack_id: "U01ABCDEF", url: "https://old.example.com", user: nil)

      patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "https://new.example.com" } }

      expect(badge_redirect.reload.url).to eq("https://new.example.com")
      expect(badge_redirect.user).to eq(user)
    end

    it "clears the link when the field is emptied" do
      badge_redirect = create(:badge_redirect, slack_id: "U01ABCDEF", url: "https://old.example.com")

      patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "" } }

      expect(badge_redirect.reload.url).to be_nil
      expect(flash[:notice]).to eq("Badge link cleared.")
    end

    it "refuses a link that isn't a web address" do
      patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "javascript:alert(1)" } }

      expect(flash[:alert]).to be_present
      expect(BadgeRedirect.for_slack_id("U01ABCDEF")).to be_nil
    end

    it "refuses to save for an account with no Slack ID" do
      user.update!(oidc_claims: {})

      patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "https://example.com" } }

      expect(flash[:alert]).to include("Connect your Slack account")
      expect(BadgeRedirect.count).to eq(0)
    end

    it "cannot touch someone else's badge" do
      other = create(:badge_redirect, slack_id: "U0OTHER", url: "https://theirs.example.com")

      patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "https://mine.example.com" } }

      expect(other.reload.url).to eq("https://theirs.example.com")
    end

    context "when a staff member has typed someone else's Slack ID into their settings" do
      before do
        create(:event_role_assignment, user: user, event: create(:event), role: :event_admin)
        patch dashboard_staff_profile_path, params: { user: { slack_user_id: "U0OTHER" } }
        expect(user.reload.slack_user_id).to eq("U0OTHER")
      end

      it "still only manages their own badge" do
        owner = create(:user, oidc_claims: { "slack_id" => "U0OTHER" })
        other = create(:badge_redirect, slack_id: "U0OTHER", url: "https://theirs.example.com", user: owner)

        get dashboard_profile_path
        expect(response.body).to include("https://badge.hackclub.com/t/U01ABCDEF")
        expect(response.body).not_to include("https://badge.hackclub.com/t/U0OTHER")

        patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "https://mine.example.com" } }

        expect(other.reload).to have_attributes(url: "https://theirs.example.com", user: owner)
        expect(BadgeRedirect.for_slack_id("U01ABCDEF").url).to eq("https://mine.example.com")
      end

      it "has no badge to manage without a Slack ID on their Hack Club account" do
        user.update!(oidc_claims: {})

        patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "https://mine.example.com" } }

        expect(BadgeRedirect.count).to eq(0)
      end
    end

    it "lets the badge's owner take back a link saved from another account" do
      badge_redirect = create(:badge_redirect, slack_id: "U01ABCDEF", url: "https://theirs.example.com", user: create(:user))

      patch dashboard_badge_redirect_path, params: { badge_redirect: { url: "https://mine.example.com" } }

      expect(badge_redirect.reload).to have_attributes(url: "https://mine.example.com", user: user)
    end
  end
end
