require "rails_helper"

RSpec.describe "Mobile sign-in", type: :request do
  let(:identity) { { "id" => "ident!NEWCOMER", "primary_email" => "Shared.Address@example.com" } }

  before do
    stub_request(:post, "https://auth.hackclub.com/oauth/token")
      .to_return(status: 200, body: { access_token: "test-access" }.to_json)
    stub_request(:get, "https://auth.hackclub.com/api/v1/me")
      .to_return(status: 200, body: { identity: identity }.to_json)
  end

  def sign_in_with_code
    post "/api/v1/session", params: { code: "test-code", redirect_uri: "attend://callback" }
  end

  it "doesn't issue a token for a user who belongs to a different Hack Club account" do
    owner = create(:user, email: "shared.address@example.com", hack_club_account_id: "ident!OWNER")

    expect { sign_in_with_code }.not_to change(MobileToken, :count)

    expect(response).to have_http_status(:unauthorized)
    expect(owner.reload.hack_club_account_id).to eq("ident!OWNER")
  end

  it "doesn't match a user without a Hack Club account when the identity has no id" do
    create(:user, email: "someone.else@example.com", hack_club_account_id: nil)
    identity.delete("id")
    identity["primary_email"] = "nobody@example.com"

    expect { sign_in_with_code }.not_to change(MobileToken, :count)

    expect(response).to have_http_status(:unauthorized)
  end

  it "signs in the user holding the Hack Club account's id" do
    user = create(:user, email: "older.address@example.com", hack_club_account_id: "ident!NEWCOMER")

    sign_in_with_code

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("user", "id")).to eq(user.id)
  end

  it "links a user who hasn't signed in with Hack Club before by email" do
    user = create(:user, email: "shared.address@example.com")

    sign_in_with_code

    expect(response).to have_http_status(:ok)
    expect(user.reload.hack_club_account_id).to eq("ident!NEWCOMER")
  end
end
