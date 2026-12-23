require "rails_helper"

RSpec.describe "Impersonation timeout", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, global_role: "global_admin") }
  let(:target) { create(:user) }

  before do
    create(:participant, user: target)
    sign_in admin
    post admin_user_impersonation_path(target)
  end

  def signed_in_user = request.env["warden"].user(:user)

  it "leaves nobody signed in when Sign out is pressed after the impersonation has expired" do
    travel ApplicationController::IMPERSONATION_TIMEOUT + 5.minutes do
      delete destroy_user_session_path
      expect(response).to redirect_to(root_path)

      get root_path
      expect(signed_in_user).to be_nil
      get admin_root_path
      expect(response).not_to have_http_status(:ok)
      expect(signed_in_user).to be_nil
    end
  end

  it "signs out during the impersonation too" do
    delete destroy_user_session_path

    get root_path
    expect(signed_in_user).to be_nil
  end

  it "still hands the browser back to the admin when any other page is opened after the hour" do
    travel ApplicationController::IMPERSONATION_TIMEOUT + 5.minutes do
      get dashboard_path

      expect(response).to redirect_to(root_path)
      expect(signed_in_user).to eq(admin)
    end
  end

  it "doesn't restore the admin once the impersonated account is gone and the browser was signed out" do
    target.participant.destroy!
    target.destroy!
    delete destroy_user_session_path
    get root_path

    travel ApplicationController::IMPERSONATION_TIMEOUT + 5.minutes do
      get root_path
      expect(signed_in_user).to be_nil
    end
  end
end
