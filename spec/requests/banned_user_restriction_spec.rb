require "rails_helper"

RSpec.describe "Banned user restriction", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { create(:user, email: "restricted@example.com") }

  before do
    create(:participant, user: user, email: user.email)
    sign_in user
  end

  it "shows the restriction page instead of the dashboard" do
    create(:ban, email: "restricted@example.com")

    get dashboard_profile_path

    expect(response).to have_http_status(:forbidden)
    expect(response.body).to include("restricted from attending Hack Club events", "attend@hackclub.com")
  end

  it "covers the message inbox and single messages" do
    participant_event = create(:participant_event, participant: user.participant)
    message = participant_event.event.messages.create!(sent_by_user: create(:user), audience: "confirmed_attendees",
      channels: %w[email], subject: "Bus times", body: "<p>The bus leaves at 9</p>", status: :completed, sent_at: 1.hour.ago)
    delivery = message.message_deliveries.create!(participant_event: participant_event, channel: "email",
      status: :delivered, delivered_at: Time.current, recipient_email: user.email)

    get dashboard_messages_path
    expect(response.body).to include("Bus times")

    create(:ban, email: "restricted@example.com")

    [ dashboard_messages_path, dashboard_message_path(delivery) ].each do |path|
      get path

      expect(response).to have_http_status(:forbidden)
      expect(response.body).not_to include("Bus times", "The bus leaves")
    end
  end

  it "matches a ban on the participant's Slack ID" do
    user.participant.update!(slack_user_id: "U0RESTRICT")
    Ban.create!(ban_slack_ids: [ BanSlackId.new(slack_id: "U0RESTRICT") ])

    get dashboard_profile_path

    expect(response).to have_http_status(:forbidden)
  end

  it "lets the user through once the ban is revoked" do
    create(:ban, email: "restricted@example.com").revoke!

    get dashboard_profile_path

    expect(response).to have_http_status(:ok)
  end

  it "doesn't restrict staff" do
    user.update!(global_role: "global_admin")
    create(:ban, email: "restricted@example.com")

    get dashboard_profile_path

    expect(response).to have_http_status(:ok)
  end
end
