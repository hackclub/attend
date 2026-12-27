require "rails_helper"

RSpec.describe TravelToolbox, type: :toolbox do
  let(:event) { create(:event, timezone: "America/New_York") }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Fictional Client", redirect_uri: "https://client.example.com/callback")
  end

  before { Current.reset }
  after { Current.reset }

  def auth_for(role)
    @auths ||= {}
    @auths[role] ||= begin
      user = create(:event_role_assignment, event: event, user: create(:user), role: role).user
      token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id, scopes: "participants:read")
      Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)
    end
  end

  def journeys_as(role, **params)
    Current.reset
    call_tool("travel_index", params: { "event_id" => event.id, **params.stringify_keys }, as: auth_for(role))
    JSON.parse(tool_response.text) if tool_response.success?
  end

  def traveller(**travel)
    registration = create(:participant_event, event: event)
    # Afterwards, because adding travel re-derives the status.
    registration.travels.create!(**travel).tap { registration.update_columns(status: "complete") }
  end

  let!(:car) do
    # 02:30 UTC on the 16th is still the 15th at the event.
    traveller(direction: "inbound", mode: "car", origin_address: "1 Fictional Street", expected_arrival_time: "2027-07-15T22:30", notes: "Aunt is driving")
  end
  let!(:train) { traveller(direction: "inbound", mode: "train", pickup_dismissed_at: Time.current, arrival_time: "2027-07-16T09:00") }
  let!(:home) { traveller(direction: "outbound", mode: "bus") }

  it "lists journeys in order on the event's clock, with counts" do
    body = journeys_as("ops")

    expect(body["journeys"].map { |journey| journey["travel_id"] }).to eq([ car.id, train.id, home.id ])
    expect(body["journeys"].first).to include("date" => "2027-07-15", "time" => "2027-07-15T22:30:00-04:00",
      "route" => "1 Fictional Street", "pickup_state" => "awaiting_pickup")
    expect(body["counts"]).to include("total" => 3, "inbound" => 2, "unscheduled" => 1, "awaiting_pickup" => 1, "pickup_not_needed" => 1)
  end

  it "filters and pages, keeping counts for the whole event" do
    { { direction: "outbound" } => [ home ], { date: "2027-07-15" } => [ car ], { date: "unscheduled" } => [ home ],
      { pickup_state: "pickup_not_needed" } => [ train ], { direction: "outbound", date: "2027-07-15" } => [] }.each do |filters, expected|
      body = journeys_as("ops", **filters)
      expect(body["journeys"].map { |journey| journey["travel_id"] }).to eq(expected.map(&:id)), filters.inspect
      expect(body).to include("total" => expected.size, "counts" => include("total" => 3))
    end

    expect(journeys_as("ops", limit: 2)).to include("next_offset" => 2)
    expect(journeys_as("ops", limit: 2, offset: 2)).to include("next_offset" => nil, "journeys" => [ include("travel_id" => home.id) ])

    journeys_as("ops", date: "tomorrow")
    expect(tool_response).to be_error
  end

  it "hides pickup addresses from limited staff" do
    journeys_as("limited")
    expect(tool_response.text).not_to include("Fictional Street")
  end

  it "gives an anonymized connection no address or typed text" do
    McpConnectionSetting.create!(application: application, resource_owner_id: auth_for("ops").resource_owner.id.to_s).anonymize!(:consent)
    body = journeys_as("ops")
    expect(body["journeys"].first).to include("name" => "J.D.", "route" => "[redacted]", "notes" => "[redacted]")
    expect(tool_response.text).not_to match(/Fictional Street|Aunt/)
  end

  it "refuses read-only staff, staff elsewhere and connections scoped elsewhere" do
    journeys_as("read_only")
    expect(tool_response).to be_error
    journeys_as("ops", event_id: create(:event).id)
    expect(tool_response).to be_error

    McpConnectionSetting.create!(application: application, resource_owner_id: auth_for("ops").resource_owner.id.to_s)
      .narrow_events!([ create(:event).id ])
    journeys_as("ops")
    expect(tool_response).to be_error
  end
end
