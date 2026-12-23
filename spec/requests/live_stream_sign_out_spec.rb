require "rails_helper"

RSpec.describe "Signing out of live streams", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { create(:user) }

  before { sign_in user }

  it "closes the person's open live connections" do
    get root_path

    expect { delete destroy_user_session_path }
      .to have_broadcasted_to("action_cable/#{user.to_gid_param}").with(hash_including(type: "disconnect"))
  end

  it "still signs them out when the connections can't be closed" do
    get root_path
    allow(ActionCable.server).to receive(:remote_connections).and_raise(ActiveRecord::ConnectionNotEstablished)

    delete destroy_user_session_path
    get root_path

    expect(controller.current_user).to be_nil
  end
end
