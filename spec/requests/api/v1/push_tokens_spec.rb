require "rails_helper"

RSpec.describe "API v1 push tokens", type: :request do
  let(:phone) { "ExponentPushToken[made-up-phone]" }
  let(:first_person) { create(:user) }
  let(:next_person) { create(:user) }

  def headers_for(user)
    { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }
  end

  def register(user)
    post "/api/v1/push_tokens", params: { token: phone }, headers: headers_for(user)
  end

  it "registers a phone once, however often the app asks" do
    2.times { register(first_person) }

    expect(response).to have_http_status(:ok)
    expect(PushToken.sole).to have_attributes(user: first_person, token: phone, platform: "expo")
  end

  it "moves a shared phone to the person who signs in on it next" do
    register(first_person)
    register(next_person)

    expect(response).to have_http_status(:ok)
    expect(PushToken.sole.user).to eq(next_person)
    expect(first_person.push_tokens).to be_empty
  end

  it "refuses a blank token" do
    post "/api/v1/push_tokens", params: { token: "" }, headers: headers_for(first_person)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(PushToken.count).to eq(0)
  end

  it "stops alerts when the app signs out" do
    register(first_person)
    delete "/api/v1/push_tokens/#{ERB::Util.url_encode(phone)}", headers: headers_for(first_person)

    expect(response).to have_http_status(:ok)
    expect(PushToken.count).to eq(0)
  end

  it "doesn't let one person remove another's phone" do
    register(next_person)
    delete "/api/v1/push_tokens/#{ERB::Util.url_encode(phone)}", headers: headers_for(first_person)

    expect(response).to have_http_status(:not_found)
    expect(PushToken.sole.user).to eq(next_person)
  end
end
