require "rails_helper"

RSpec.describe "Choosing an event's Slack channel", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:staff) { create(:user, oidc_claims: { "slack_id" => "U0STAFF" }) }
  let(:members) { Set["U0STAFF"] }
  let(:slack_service) { instance_double(SlackService, channel_member_ids: members) }

  before do
    create(:event_role_assignment, user: staff, event: event, role: :ops)
    allow(SlackService).to receive(:new).and_return(slack_service)
    sign_in staff
  end

  def save_channel(channel_id)
    patch admin_event_integrations_path(event), params: { event: { slack_channel_id: channel_id } }
  end

  it "saves a channel the person is in" do
    save_channel(" c0event1 ")

    expect(slack_service).to have_received(:channel_member_ids).with(channel_id: "C0EVENT1")
    expect(event.reload.slack_channel_id).to eq("C0EVENT1")
  end

  it "refuses a channel they aren't in" do
    members.clear
    save_channel("C0EVENT1")

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.body).to include("is a channel you&#39;re not in")
    expect(event.reload.slack_channel_id).to be_nil
  end

  it "goes by the Slack account Hack Club Auth vouches for, not one typed on the profile" do
    members.replace([ "U0COLLEAGUE" ])
    staff.update!(slack_user_id: "U0COLLEAGUE")
    save_channel("C0EVENT1")

    expect(event.reload.slack_channel_id).to be_nil
  end

  it "refuses when Slack won't say who is in the channel" do
    allow(slack_service).to receive(:channel_member_ids).and_raise(SlackService::Error, "channel_not_found")
    save_channel("C0EVENT1")

    expect(response.body).to include("couldn&#39;t be checked with Slack")
    expect(event.reload.slack_channel_id).to be_nil
  end

  it "refuses another event's channel unless they run that event too" do
    other = create(:event, slack_channel_id: "C0SHARED")
    save_channel("C0SHARED")
    expect(event.reload.slack_channel_id).to be_nil

    create(:event_role_assignment, user: staff, event: other, role: :ops)
    save_channel("C0SHARED")
    expect(event.reload.slack_channel_id).to eq("C0SHARED")
  end

  it "leaves a saved channel alone when something else is changed, and lets it be cleared" do
    event.update!(slack_channel_id: "C0EVENT1")
    members.clear

    patch admin_event_integrations_path(event), params: { event: { slack_channel_id: "C0EVENT1", github_linking: "off" } }
    expect(response).to have_http_status(:redirect)
    expect(slack_service).not_to have_received(:channel_member_ids)

    save_channel("")
    expect(event.reload.slack_channel_id).to be_nil
  end

  it "lets a global admin set any event channel but never one of Attend's own" do
    sign_in create(:user, global_role: "global_admin")
    save_channel("C0EVENT1")
    expect(event.reload.slack_channel_id).to eq("C0EVENT1")

    save_channel(SendIncidentToSlackJob::CONDUCT_CHANNEL_ID)
    expect(response.body).to include("one of Attend&#39;s own channels")
    expect(event.reload.slack_channel_id).to eq("C0EVENT1")
  end
end
