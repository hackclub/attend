require "rails_helper"

# Web sessions live in a cookie, so ending one has to work against a copy of it
# too, not just clear it from the browser it is in.
RSpec.describe "Ending sessions", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:user) { create(:user, email: "robin@example.com", hack_club_account_id: "hca-example-robin") }
  let(:admin) { create(:user, global_role: "global_admin") }

  before { create(:participant, user: user) }

  def session_cookie_for(person)
    sign_in person
    get dashboard_profile_path
    expect(response).to have_http_status(:ok)
    header = cookies.to_hash.map { |name, value| "#{name}=#{CGI.escape(value)}" }.join("; ")
    reset!
    header
  end

  # Whether a browser holding only this cookie is still signed in.
  def signed_in_with?(cookie)
    reset!
    get dashboard_profile_path, headers: { "Cookie" => cookie }
    response.status == 200
  end

  def hack_club_sign_in(person)
    OmniAuth.config.test_mode = true
    OmniAuth.config.mock_auth[:hack_club] = OmniAuth::AuthHash.new(
      provider: "hack_club", uid: person.hack_club_account_id, info: { email: person.email, name: "Robin Example" }
    )
    get "/users/auth/hack_club/callback"
  ensure
    OmniAuth.config.mock_auth[:hack_club] = nil
    OmniAuth.config.test_mode = false
  end

  it "keeps a cookie working from request to request" do
    cookie = session_cookie_for(user)

    2.times { expect(signed_in_with?(cookie)).to be(true) }
  end

  describe "signing out everywhere" do
    let!(:mobile_token) { MobileToken.generate_for(user) }
    let!(:push_token) { user.push_tokens.create!(token: "ExponentPushToken[example]", platform: "expo") }
    let!(:mcp_token) do
      application = Toolchest::OauthApplication.create!(name: "Test Client", redirect_uri: "https://client.example.com/callback")
      Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id.to_s, scopes: "events:read")
    end

    it "ends the person's other browsers, phones and connected apps, and this session" do
      elsewhere = session_cookie_for(user)
      someone_else = session_cookie_for(admin)
      sign_in user

      get dashboard_profile_path
      expect(response.body).to include("Sign out everywhere")
      delete dashboard_sessions_path

      expect(response).to redirect_to(root_path)
      get dashboard_profile_path
      expect(response).not_to have_http_status(:ok)
      expect(signed_in_with?(elsewhere)).to be(false)
      expect(MobileToken.find_by_token(mobile_token.token)).to be_nil
      expect(PushToken.exists?(push_token.id)).to be(false)
      expect(Toolchest::OauthAccessToken.find_by_token(mcp_token.raw_token)).to be_nil
      expect(signed_in_with?(someone_else)).to be(true)
    end

    it "lets them sign in again afterwards" do
      user.end_all_sessions!

      expect(signed_in_with?(session_cookie_for(user.reload))).to be(true)
    end

    it "can be done for someone by a global admin, and is audit-logged" do
      elsewhere = session_cookie_for(user)
      sign_in admin

      get admin_user_path(user)
      expect(response.body).to include("Sign out everywhere")
      post sign_out_everywhere_admin_user_path(user)

      expect(response).to redirect_to(admin_user_path(user))
      expect(AuditLog.sign_out_everywhere.sole).to have_attributes(actor: admin, record: user)
      expect(signed_in_with?(elsewhere)).to be(false)
      expect(MobileToken.find_by_token(mobile_token.token)).to be_nil
    end

    it "leaves API tokens working, and tells the admin so" do
      user.update!(global_role: "global_admin")
      api_token = GlobalApiToken.generate_for(user, name: "Example integration")
      sign_in admin

      get admin_user_path(user)
      confirmation = response.parsed_body.at_css("form[action='#{sign_out_everywhere_admin_user_path(user)}']")["data-turbo-confirm"]
      expect(confirmation).to include("API tokens they created keep working until they are revoked separately")
      post sign_out_everywhere_admin_user_path(user)

      expect(GlobalApiToken.find_by_token(api_token.token)).to eq(api_token)
    end

    it "can't be done to someone else by event staff" do
      staff = create(:user)
      create(:event_role_assignment, user: staff, event: create(:event), role: "event_admin")
      elsewhere = session_cookie_for(user)
      sign_in staff

      post sign_out_everywhere_admin_user_path(user)

      expect(signed_in_with?(elsewhere)).to be(true)
      expect(MobileToken.find_by_token(mobile_token.token)).to be_present
    end

    it "closes the way back to an admin's account from a session that is impersonating" do
      sign_in admin
      post admin_user_impersonation_path(user)
      admin.end_all_sessions!

      delete stop_impersonation_path
      expect(request.env["warden"].user(:user)).not_to eq(admin)
      get root_path
      expect(request.env["warden"].user(:user)).to be_nil
    end

    it "isn't offered to an admin impersonating the person" do
      sign_in admin
      post admin_user_impersonation_path(user)

      expect { delete dashboard_sessions_path }.not_to change { user.reload.session_version }
    end
  end

  describe "the longest a session lasts" do
    it "is 30 days from signing in, however much it is used" do
      cookie = session_cookie_for(user)

      travel 29.days do
        expect(signed_in_with?(cookie)).to be(true)
      end
      travel 31.days do
        expect(signed_in_with?(cookie)).to be(false)
        expect(signed_in_with?(session_cookie_for(user))).to be(true)
      end
    end
  end

  it "doesn't start an admin's 30 days again when they stop impersonating" do
    start = Time.current
    sign_in admin
    get admin_users_path

    travel_to(start + 29.days) do
      post admin_user_impersonation_path(user)
      delete stop_impersonation_path
      expect(response).to redirect_to(admin_users_path)
      get admin_users_path
      expect(response).to have_http_status(:ok)
    end
    travel_to(start + 31.days) do
      get admin_users_path
      expect(response).not_to have_http_status(:ok)
    end
  end

  describe "sessions from before any of this was recorded" do
    # A cookie as it was then: no version, and nothing about when it started.
    def old_session_cookie_for(person)
      allow(SessionLifetime).to receive(:stamp)
      session_cookie_for(person)
    ensure
      allow(SessionLifetime).to receive(:stamp).and_call_original
    end

    it "last 30 days from the person's last sign-in, even as the same copy sent again and again" do
      old = old_session_cookie_for(user)

      [ 0, 10, 29 ].each { |day| travel(day.days) { expect(signed_in_with?(old)).to be(true) } }
      [ 31, 100, 400 ].each { |day| travel(day.days) { expect(signed_in_with?(old)).to be(false) } }
    end

    it "carry on until that person next signs in" do
      old = old_session_cookie_for(user)
      expect(user.reload.session_version).to be_nil
      expect(signed_in_with?(old)).to be(true)

      reset!
      hack_club_sign_in(user)
      get dashboard_profile_path
      expect(response).to have_http_status(:ok)

      expect(signed_in_with?(old)).to be(false)
    end

    it "survive refreshing from the Hack Club account while signed in" do
      sign_in user
      get dashboard_profile_path
      hack_club_sign_in(user)

      get dashboard_profile_path
      expect(response).to have_http_status(:ok)
    end

    it "aren't ended by later sign-ins once a version is recorded" do
      hack_club_sign_in(user)

      expect { reset!; hack_club_sign_in(user) }.not_to change { user.reload.session_version }
    end
  end
end
