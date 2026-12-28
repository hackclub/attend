require "rails_helper"

RSpec.describe "Api::V1::Tickets", type: :request do
  let(:user) { create(:user) }
  let(:participant) { create(:participant, user: user, email: user.email, date_of_birth: 18.years.ago - 1.day) }
  let(:headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" } }
  let(:registration) { create(:participant_event, participant: participant) }

  def ticket
    get api_v1_ticket_path(registration), headers: headers
    expect(response).to have_http_status(:ok)
    response.parsed_body["ticket"]
  end

  it "gives a confirmed attendee their check-in code and documents" do
    complete_registration(registration)

    expect(ticket).to include("confirmed" => true, "qr_payload" => CheckinCode.for(registration),
      "can_download_ticket" => true, "can_download_excuse_letter" => true)
  end

  it "lists a registration that isn't confirmed without a code, pass or documents" do
    complete_registration(registration).set_by_staff!(:withdrawn)

    expect(ticket).to include("confirmed" => false, "qr_payload" => nil, "apple_wallet_url" => nil,
      "can_download_ticket" => false, "can_download_excuse_letter" => false)

    get google_wallet_api_v1_ticket_path(registration), headers: headers
    expect(response).to have_http_status(:forbidden)
  end
end
