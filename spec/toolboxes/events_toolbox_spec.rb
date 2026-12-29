require "rails_helper"

RSpec.describe EventsToolbox, type: :toolbox do
  let(:event) { create(:event, starts_at: Time.utc(2027, 3, 1, 9), ends_at: Time.utc(2027, 3, 3, 17)) }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Fictional Client", redirect_uri: "https://client.example.com/callback")
  end

  before { Current.reset }
  after { Current.reset }

  def update_as(role, **params)
    user = create(:event_role_assignment, event: event, user: create(:user), role: role).user
    token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id, scopes: "events:read events:write")
    auth = Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)
    call_tool("events_update", params: { "event_id" => event.id, **params.stringify_keys }, as: auth)
  end

  it "refuses to move the dates for staff below ops" do
    %w[limited safeguarding_lead].each do |role|
      expect { update_as(role, starts_at: "2027-09-01T09:00:00Z") }.not_to change { event.reload.starts_at }
      expect(tool_response).to be_error
    end
  end

  it "refuses to change the support email for staff below event admin" do
    %w[limited safeguarding_lead ops].each do |role|
      expect { update_as(role, support_email: "someone.else@hackclub.com") }.not_to change { event.reload.support_email }
      expect(tool_response).to be_error
    end

    update_as("event_admin", support_email: "fest@hackclub.com")
    expect(event.reload.support_email).to eq("fest@hackclub.com")
  end

  it "lets them change the rest, and lets ops move the dates" do
    update_as("limited", venue_name: "Fictional Hall")
    expect(tool_response).to be_success
    expect(event.reload.venue_name).to eq("Fictional Hall")

    update_as("ops", starts_at: "2027-02-01T09:00:00Z")
    expect(tool_response).to be_success
    expect(event.reload.starts_at).to eq(Time.utc(2027, 2, 1, 9))
  end
  it "declares and returns the event settings clients can change" do
    update_as("event_admin", slug: "new-slug", location_address: "1 Event Way",
      registration_open_at: "2027-01-01T09:00:00Z", registration_close_at: "2027-02-01T09:00:00Z",
      visa_options_enabled: false, roommate_preferences_enabled: false)

    expect(tool_response).to be_success
    result = JSON.parse(tool_response.text)
    expect(result).to include("slug" => "new-slug", "location_address" => "1 Event Way")
    expect(result.fetch("features")).to include("visa_options" => false, "roommate_preferences" => false)
    expect(event.reload.registration_open_at).to eq(Time.utc(2027, 1, 1, 9))
    expect(event.registration_close_at).to eq(Time.utc(2027, 2, 1, 9))
    expect(AuditLog.for_record(event).where(action: :record_update).last.metadata["source"]).to eq("mcp")
  end

  it "lets ops change visa requirement fields and treats null as omitted" do
    update_as("ops", visa_options_enabled: false, location_city: nil, support_email: nil)
    expect(tool_response).to be_success
    expect(event.reload).to have_attributes(visa_options_enabled: false, location_city: "San Francisco",
      support_email: "support@hackclub.com")
  end

  it "accepts registration, location, and feature parameters when creating an event" do
    user = create(:user, global_role: :global_admin)
    token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id, scopes: "events:write")
    auth = Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)

    call_tool("events_create", params: {
      "name" => "New Event", "slug" => "new-event", "support_email" => "event@hackclub.com",
      "location_address" => "1 Event Way", "registration_open_at" => "2027-01-01T09:00:00Z",
      "registration_close_at" => "2027-02-01T09:00:00Z", "visa_options_enabled" => false,
      "roommate_preferences_enabled" => false
    }, as: auth)

    expect(tool_response).to be_success
    created = Event.find_by!(slug: "new-event")
    expect(created).to have_attributes(location_address: "1 Event Way", registration_open_at: Time.utc(2027, 1, 1, 9),
      registration_close_at: Time.utc(2027, 2, 1, 9), visa_options_enabled: false, roommate_preferences_enabled: false)
    expect(AuditLog.for_record(created).find_by!(action: :record_create).metadata["source"]).to eq("mcp")
  end
end
