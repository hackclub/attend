require "rails_helper"

# See config/initializers/toolchest_refresh_rotation.rb.
RSpec.describe "MCP OAuth refresh token rotation", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:user) { create(:user, global_role: "global_admin") }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Test Client", redirect_uri: "https://client.example.com/callback")
  end
  let(:tokens) { Toolchest::OauthAccessToken }

  def issue(scopes: "events:read participants:read")
    tokens.create_for(application: application, resource_owner_id: user.id.to_s, scopes: scopes)
  end

  def refresh(raw)
    post "/mcp/oauth/token", params: { grant_type: "refresh_token", refresh_token: raw }
    response.parsed_body
  end

  it "ends the whole connection when a used refresh token turns up again" do
    first = issue
    second = refresh(first.raw_refresh_token)
    third = refresh(second["refresh_token"])

    travel 5.minutes do
      expect(refresh(first.raw_refresh_token)["error"]).to eq("invalid_grant")

      expect(tokens.find_by_token(third["access_token"])).to be_nil
      expect(refresh(third["refresh_token"])["error"]).to eq("invalid_grant")
    end
  end

  it "leaves the person's other connections alone" do
    first = issue
    other = issue
    refresh(first.raw_refresh_token)

    travel(5.minutes) { refresh(first.raw_refresh_token) }

    expect(other.reload).not_to be_revoked
  end

  it "keeps the connection when a client sends the same refresh twice at once" do
    first = issue
    second = refresh(first.raw_refresh_token)

    expect(refresh(first.raw_refresh_token)["error"]).to eq("invalid_grant")

    expect(tokens.find_by_token(second["access_token"])).to be_present
  end

  it "lets a refresh token be used up only once" do
    token = issue
    same_token = tokens.find(token.id)

    expect(token.use_up!).to be(true)
    expect(same_token.use_up!).to be(false)
  end

  it "takes in tokens issued before families were recorded" do
    first = issue
    first.update_columns(family_id: nil)
    second = refresh(first.raw_refresh_token)
    expect(tokens.find_by_token(second["access_token"]).family_id).to be_present

    travel 5.minutes do
      refresh(first.raw_refresh_token)
      expect(tokens.find_by_token(second["access_token"])).to be_nil
    end
  end

  describe "approving an app again" do
    def approve(scopes)
      post "/mcp/oauth/authorize", params: {
        response_type: "code", client_id: application.uid, redirect_uri: application.redirect_uri,
        code_challenge: Base64.urlsafe_encode64(Digest::SHA256.digest("verifier"), padding: false),
        code_challenge_method: "S256", scope: scopes, original_scope: "events:read participants:read"
      }
      Rack::Utils.parse_query(URI.parse(response.location).query)["code"]
    end

    def exchange(code)
      post "/mcp/oauth/token", params: {
        grant_type: "authorization_code", code: code, client_id: application.uid,
        redirect_uri: application.redirect_uri, code_verifier: "verifier"
      }
      response.parsed_body
    end

    before { sign_in user }

    it "ends tokens and codes from the earlier approval, so fewer scopes means fewer scopes" do
      wide = exchange(approve(%w[events:read participants:read]))
      unused_code = approve(%w[events:read participants:read])
      narrow = exchange(approve(%w[events:read]))

      expect(tokens.find_by_token(wide["access_token"])).to be_nil
      expect(refresh(wide["refresh_token"])["error"]).to eq("invalid_grant")
      expect(exchange(unused_code)["error"]).to eq("invalid_grant")
      expect(narrow["scope"]).to eq("events:read")
      expect(tokens.find_by_token(narrow["access_token"])).to be_present
    end

    it "leaves tokens alone when the person presses Deny, and other people's always" do
      mine = issue
      other = tokens.create_for(application: application, resource_owner_id: create(:user).id.to_s, scopes: "events:read")

      delete "/mcp/oauth/authorize", params: { client_id: application.uid, redirect_uri: application.redirect_uri }
      expect(mine.reload).not_to be_revoked

      approve(%w[events:read])
      expect(mine.reload).to be_revoked
      expect(other.reload).not_to be_revoked
    end
  end
end
