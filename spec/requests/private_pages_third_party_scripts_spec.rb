require "rails_helper"

# Analytics and the docs assistant see the address and content of the page
# they are on. On these pages the address is the way in.
RSpec.describe "Third-party scripts on pages with a private address", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:scripts) { [ "plausible.io/js", "widget.mintlify.com/v1/embed.js", "umami.example/script.js" ] }

  before do
    allow(UmamiAnalytics).to receive_messages(website_id: "umami-site", host: "https://umami.example")
  end

  def loaded
    Nokogiri::HTML(response.body).css("script[src]").map { |script| script["src"] }.join(" ")
  end

  def turbo_off?
    Nokogiri::HTML(response.body).at_css("body")["data-turbo"] == "false"
  end

  it "leaves them off guardian portal pages, live or expired" do
    link = create(:guardian_participant_event)
    token = link.generate_invite_token!

    [ guardian_portal_path(token: token), guardian_portal_step_path(token: token, step: "details"),
      guardian_portal_path(token: "no-such-link"), guardian_portal_center_path ].each do |path|
      get path

      expect(loaded).not_to include(*scripts)
      expect(response.headers["Referrer-Policy"]).to eq("strict-origin")
      expect(turbo_off?).to be(true)
    end
  end

  it "leaves them off event invites, Stop texts links and participant invitations" do
    [ "/event-invites/no-such-invite", sms_opt_out_path("12025550123-abcdef"), onboarding_path(invite: "no-such-invite") ].each do |path|
      get path

      expect(response.body).not_to be_empty
      expect(loaded).not_to include(*scripts)
      expect(turbo_off?).to be(true)
    end
  end

  it "leaves them off the welcome page of an event invite, in the admin layout" do
    invite = create(:event_creation_invite)
    sign_in create(:user, email: invite.email)

    get admin_event_creation_invite_welcome_path(invite.issue_token!)

    expect(response).to have_http_status(:ok)
    expect(loaded).not_to include(*scripts)
    expect(turbo_off?).to be(true)
  end

  it "keeps them on ordinary pages" do
    get root_path

    expect(loaded).to include(*scripts)
    expect(turbo_off?).to be(false)
    expect(response.headers["Referrer-Policy"]).to eq("strict-origin-when-cross-origin")
  end
end
