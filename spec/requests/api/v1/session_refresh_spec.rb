require "rails_helper"

RSpec.describe "Refreshing a mobile token", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:user) { create(:user) }

  def refresh(token)
    post "/api/v1/session/refresh", headers: { "Authorization" => "Bearer #{token}" }
    response.parsed_body["token"]
  end

  it "carries a sign-in on for 90 days and no further" do
    start = Time.current
    token = MobileToken.generate_for(user).token

    (10..80).step(10) do |day|
      travel_to(start + day.days) { token = refresh(token) }
      expect(response).to have_http_status(:ok)
    end
    travel_to(start + 89.days) { token = refresh(token) }
    expect(response).to have_http_status(:ok)

    travel_to(start + 91.days) do
      expect(refresh(token)).to be_nil
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  it "counts tokens from before sign-in was recorded from when they were made" do
    token = MobileToken.generate_for(user)
    token.update_columns(signed_in_at: nil)

    fresh = refresh(token.token)

    expect(response).to have_http_status(:ok)
    expect(MobileToken.find_by_token(fresh).signed_in_at).to be_within(1.second).of(token.created_at)
  end

  it "stops recommending a refresh that would be refused" do
    token = MobileToken.generate_for(user, expires_in: 1.day, signed_in_at: 91.days.ago)

    expect(token).to be_active
    expect(token.needs_refresh?).to be(false)
  end
end
