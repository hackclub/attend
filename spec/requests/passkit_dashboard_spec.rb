require "rails_helper"

RSpec.describe "Passkit dashboard", type: :request do
  include Devise::Test::IntegrationHelpers

  paths = %w[/passkit/dashboard/passes /passkit/dashboard/logs /passkit/dashboard/previews]

  paths.each do |path|
    it "hides #{path} from signed-out visitors, whatever login they send" do
      get path
      expect(response).to have_http_status(:not_found)

      get path, headers: { "Authorization" => "Basic" }
      expect(response).to have_http_status(:not_found)
    end

    it "hides #{path} from signed-in people who aren't global admins" do
      user = create(:user)
      create(:event_role_assignment, user: user, event: create(:event), role: "event_admin")
      sign_in user

      get path
      expect(response).to have_http_status(:not_found)
    end

    it "opens #{path} for a global admin" do
      sign_in create(:user, global_role: "global_admin")

      get path
      expect(response).to have_http_status(:ok)
    end
  end

  it "leaves the API Wallet calls public" do
    post "/passkit/api/v1/log", params: { logs: [ "Example device message" ] }, as: :json
    expect(response).to have_http_status(:ok)
  end
end
