require "rails_helper"

# The Umami tracker and the meta tags app/javascript/utils/umami.js reads.
RSpec.describe "Umami analytics", type: :request do
  include Devise::Test::IntegrationHelpers

  def html
    Nokogiri::HTML(response.body)
  end

  # Read by app/javascript/utils/umami.js, which loads the tracker itself.
  def config
    meta("umami-config")
  end

  def tracker_script
    html.at_css("script[src*='umami']")
  end

  def meta(name)
    html.at_css("meta[name='#{name}']")
  end

  it "stays off without a website id, as in development and test" do
    get root_path

    expect(config).to be_nil
    expect(tracker_script).to be_nil
    expect(meta("umami-page")).to be_nil
  end

  context "with a website id" do
    before do
      allow(UmamiAnalytics).to receive_messages(website_id: "umami-site", host: "https://umami.example")
    end

    it "leaves loading the tracker to Attend's JavaScript, so nothing is sent before its redaction is in place" do
      get root_path

      expect(tracker_script).to be_nil
      expect(config["data-src"]).to eq("https://umami.example/script.js")
      expect(config["data-website-id"]).to eq("umami-site")
      expect(meta("umami-page")["content"]).to eq("home#index")
      expect(meta("umami-user")).to be_nil
    end

    it "names a signed-in person by their user id and kind of account only" do
      user = create(:user)
      sign_in user

      get dashboard_path
      follow_redirect! while response.redirect?

      expect(meta("umami-user")["content"]).to eq(user.id)
      expect(meta("umami-user")["data-account-type"]).to eq("member")
      expect(html.css("meta[name^='umami']").to_html).not_to include(user.email)
    end

    it "marks global admins, in the admin layout too" do
      admin = create(:user, global_role: "global_admin")
      sign_in admin

      get admin_root_path

      expect(config).to be_present
      expect(meta("umami-user")["data-account-type"]).to eq("global_admin")
      expect(meta("umami-page")["content"]).to start_with("admin/")
    end

    it "doesn't count an admin impersonating someone as either of them" do
      admin = create(:user, global_role: "global_admin")
      user = create(:user)
      sign_in admin
      post admin_user_impersonation_path(user)

      get dashboard_path
      follow_redirect! while response.redirect?

      expect(config).to be_present
      expect(meta("umami-user")).to be_nil
    end

    it "marks a private page so a Turbo visit to it sends nothing" do
      get guardian_portal_path(token: "no-such-link")

      expect(config).to be_nil
      expect(tracker_script).to be_nil
      expect(meta("umami-private")["content"]).to eq("true")
    end

    it "lets the tracker count the API reference itself, which has no Turbo" do
      get docs_path

      expect(tracker_script["src"]).to eq("https://umami.example/script.js")
      expect(tracker_script["data-auto-pageview"]).to be_nil
      expect(tracker_script["data-exclude-search"]).to eq("true")
      expect(config).to be_nil
    end
  end
end
