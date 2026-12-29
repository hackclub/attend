require "rails_helper"

RSpec.describe "Slack OAuth", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:slack_service) { instance_double(SlackService) }
  let(:user) { create(:user) }
  let(:participant) { create(:participant, user: user) }
  let(:participant_event) do
    create(:participant_event, participant: participant, status: :complete,
                               event: create(:event, slack_channel_id: "C123"))
  end
  let(:token) { participant_event.signed_id(purpose: :slack_connect) }

  before do
    allow(SlackService).to receive(:new).and_return(slack_service)
    allow(slack_service).to receive(:authorization_url) { |**args| "https://slack.example.com/authorize?state=#{args[:state]}" }
    allow(slack_service).to receive(:exchange_code_for_token)
      .and_return({ slack_user_id: "U1", team_id: "T1", team_name: "Hack Club" })
    allow(slack_service).to receive(:invite_to_channel)
  end

  # Opens the link and returns the state Slack would send back.
  def start_linking
    get slack_connect_path(token)
    Rack::Utils.parse_query(URI.parse(response.location).query)["state"]
  end

  def finish_linking(state = start_linking)
    get slack_oauth_callback_path, params: { code: "abc", state: state }
  end

  it "adds the participant to the event channel" do
    sign_in user
    perform_enqueued_jobs { finish_linking }

    expect(slack_service).to have_received(:invite_to_channel).with(channel_id: "C123", user_id: "U1")
    expect(participant.reload.slack_user_id).to eq("U1")
  end

  it "links Slack but skips the channel for a banned participant" do
    participant_event
    create(:ban, email: participant.email)

    sign_in user
    perform_enqueued_jobs { finish_linking }

    expect(slack_service).not_to have_received(:invite_to_channel)
    expect(participant.reload.slack_user_id).to eq("U1")
    expect(response).to redirect_to(slack_success_path)
  end

  %w[in_progress awaiting_guardian withdrawn rejected].each do |status|
    it "links Slack but skips the channel for a registration that is #{status}" do
      participant_event.update_column(:status, status)

      sign_in user
      perform_enqueued_jobs { finish_linking }

      expect(slack_service).not_to have_received(:invite_to_channel)
      expect(participant.reload.slack_user_id).to eq("U1")
      expect(flash[:notice]).to eq("Slack account linked successfully!")
    end
  end

  it "asks for the channel again when the same account is linked again" do
    participant.update!(slack_user_id: "U1")
    token

    sign_in user
    perform_enqueued_jobs { finish_linking }

    expect(slack_service).to have_received(:invite_to_channel).with(channel_id: "C123", user_id: "U1").once
  end

  describe "who may use the link" do
    it "asks someone signed out to sign in first, then brings them back" do
      get slack_connect_path(token)

      expect(response).to redirect_to(root_path)
      expect(session[:user_return_to]).to eq(slack_connect_path(token))
      expect(slack_service).not_to have_received(:authorization_url)
    end

    it "refuses the event's own staff" do
      staff = create(:user)
      create(:event_role_assignment, user: staff, event: participant_event.event, role: :event_admin)
      sign_in staff

      get slack_connect_path(token)

      expect(response).to redirect_to(slack_error_path)
      expect(slack_service).not_to have_received(:authorization_url)
    end

    it "won't finish for a different account than the one that started" do
      sign_in user
      state = start_linking
      sign_in create(:user)
      finish_linking(state)

      expect(response).to redirect_to(slack_error_path)
      expect(participant.reload.slack_user_id).to be_nil
    end

    it "won't finish in a browser that never opened the link" do
      sign_in user
      get slack_oauth_callback_path, params: { code: "abc", state: "xyz" }

      expect(response).to redirect_to(slack_error_path)
      expect(participant.reload.slack_user_id).to be_nil
    end

    it "accepts each state once" do
      sign_in user
      state = start_linking
      finish_linking(state)
      finish_linking(state)

      expect(response).to redirect_to(slack_error_path)
      expect(slack_service).to have_received(:exchange_code_for_token).once
    end

    it "expires an attempt left open for more than an hour" do
      sign_in user
      state = start_linking

      travel 2.hours do
        finish_linking(state)
      end

      expect(response).to redirect_to(slack_error_path)
      expect(participant.reload.slack_user_id).to be_nil
    end
  end

  it "gives staff a link that goes through the participant's sign-in" do
    sign_in create(:user, global_role: "global_admin")

    get slack_invite_link_admin_event_participant_path(participant_event.event, participant_event)

    link = Nokogiri::HTML(response.body).at_css("#slack-invite-url")["value"]
    expect(URI.parse(link).path).to start_with("/slack/connect/")
  end

  it "points the participant's own Connect Slack button at the same place" do
    participant_event
    sign_in user

    get dashboard_profile_path

    links = Nokogiri::HTML(response.body).css("a").select { |a| a.text.strip == "Connect Slack" }
    expect(links).not_to be_empty
    expect(links.map { |a| a["href"] }).to all(start_with("/slack/connect/"))
  end
end
