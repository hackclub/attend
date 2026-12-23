require "rails_helper"

RSpec.describe "Banned participants on the mobile API", type: :request do
  let(:user) { create(:user, email: "restricted@example.com") }
  let(:participant) { create(:participant, user: user, email: user.email) }
  let!(:ticket) { create(:participant_event, participant: participant, status: :complete) }
  let(:headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" } }
  let(:message) do
    ticket.event.messages.create!(sent_by_user: create(:user), audience: "confirmed_attendees", channels: %w[email],
      subject: "Bus times", body: "<p>The bus leaves at 9</p>", status: :completed, sent_at: 1.hour.ago)
  end

  before do
    message.message_deliveries.create!(participant_event: ticket, channel: "email", status: :delivered,
      delivered_at: Time.current, recipient_email: user.email)

    stub_request(:post, "https://auth.hackclub.com/oauth/token")
      .to_return(status: 200, body: { access_token: "example" }.to_json)
    stub_request(:get, "https://auth.hackclub.com/api/v1/me")
      .to_return(status: 200, body: { identity: { id: "ident!example", primary_email: user.email } }.to_json)
  end

  def requests
    {
      "ticket list" => -> { get api_v1_tickets_path, headers: headers },
      "ticket" => -> { get api_v1_ticket_path(ticket), headers: headers },
      "inbox" => -> { get api_v1_messages_path, headers: headers },
      "message" => -> { get "/api/v1/messages/#{message.id}", headers: headers },
      "token refresh" => -> { post "/api/v1/session/refresh", headers: headers },
      "sign-in" => -> { post "/api/v1/session", params: { code: "example" } }
    }
  end

  it "refuses tickets, messages, sign-in and refresh to someone on an active ban" do
    headers
    create(:ban, email: user.email)

    requests.each do |name, request|
      expect { request.call }.not_to change(MobileToken, :count)
      expect(response).to have_http_status(:forbidden), "#{name} answered #{response.status}"
      expect(response.parsed_body.keys).to eq([ "error" ])
    end
  end

  it "still lets them sign out" do
    headers
    create(:ban, email: user.email)

    delete "/api/v1/session", headers: headers

    expect(response).to have_http_status(:ok)
  end

  it "serves everyone else, including once a ban is revoked" do
    create(:ban, email: user.email).revoke!

    requests.each do |name, request|
      request.call
      expect(response).to have_http_status(:ok), "#{name} answered #{response.status}"
    end
  end

  it "doesn't restrict staff" do
    create(:event_role_assignment, user: user, event: create(:event), role: "ops")
    create(:ban, email: user.email)

    requests.each do |name, request|
      request.call
      expect(response).to have_http_status(:ok), "#{name} answered #{response.status}"
    end
  end
end
