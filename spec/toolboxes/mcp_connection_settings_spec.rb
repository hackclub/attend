require "rails_helper"

# End-to-end through the MCP router: per-connection event scoping and
# anonymization, enforced for whichever tool gets called rather than per
# serializer. See McpConnectionSetting and Mcp::ResponseFilter.
RSpec.describe "MCP connection settings", type: :toolbox do
  let(:user) { create(:user) }
  let(:assemble) { create(:event, name: "Assemble") }
  let(:undercity) { create(:event, name: "Undercity") }

  let(:application) do
    Toolchest::OauthApplication.create!(
      name: "Poke", redirect_uri: "https://poke.example.com/callback"
    )
  end

  let(:token) do
    Toolchest::OauthAccessToken.create_for(
      application: application,
      resource_owner_id: user.id,
      scopes: "events:read participants:read participants:write groups:read"
    )
  end

  let(:auth) do
    Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)
  end

  let(:ticket_token) do
    Toolchest::OauthAccessToken.create_for(
      application: application, resource_owner_id: user.id, scopes: "tickets:read"
    )
  end

  let(:ticket_auth) do
    Toolchest::AuthContext.new(resource_owner: user, scopes: ticket_token.scopes_array, token: ticket_token)
  end

  let(:settings) do
    McpConnectionSetting.create!(application: application, resource_owner_id: user.id.to_s)
  end

  before do
    create(:event_role_assignment, user: user, event: assemble, role: "event_admin")
    create(:event_role_assignment, user: user, event: undercity, role: "event_admin")
  end

  def json = JSON.parse(tool_response.text)

  describe "event scoping" do
    it "lists every accessible event when the connection is unrestricted" do
      settings

      call_tool("events_index", as: auth)

      expect(tool_response).to be_success
      expect(json["events"].map { |e| e["name"] }).to contain_exactly("Assemble", "Undercity")
    end

    it "lists only the connection's events when it is restricted" do
      settings.narrow_events!([ assemble.id ])

      call_tool("events_index", as: auth)

      expect(json["events"].map { |e| e["name"] }).to eq([ "Assemble" ])
    end

    it "refuses an event outside the connection's scope, and says who can change it" do
      settings.narrow_events!([ assemble.id ])

      call_tool("events_show", params: { "event_id" => undercity.id }, as: auth)

      expect(tool_response).to be_error
      expect(tool_response).to include_text("scoped to Assemble")
      expect(tool_response).to include_text("Profile → Connections")
    end

    it "hides registrations in out-of-scope events" do
      settings.narrow_events!([ assemble.id ])
      participant = create(:participant, legal_first_name: "Kim", legal_last_name: "Doe")
      create(:participant_event, participant: participant, event: undercity)

      call_tool("participants_search", params: { "query" => "kim" }, as: auth)

      expect(json["participants"]).to be_empty
    end

    it "refuses a record that isn't linked to any event" do
      settings.narrow_events!([ assemble.id ])
      ticket = Ticket.create!(channel: "sms", phone_number: "+14155550101", status: "open")

      call_tool("tickets_show", params: { "ticket_id" => ticket.id }, as: ticket_auth)

      expect(tool_response).to be_error
      expect(tool_response).to include_text("isn't linked to any event")
    end

    it "still refuses events the user has no role on at all" do
      other = create(:event, name: "Elsewhere")
      settings

      call_tool("events_show", params: { "event_id" => other.id }, as: auth)

      expect(tool_response).to be_error
      expect(tool_response).to include_text("You don't have access to Elsewhere")
    end
  end

  describe "anonymization" do
    let(:participant) do
      create(:participant, legal_first_name: "Kim", legal_last_name: "Doe",
                           email: "kim@example.com", phone: "+1 415 555 0100")
    end

    before { create(:participant_event, participant: participant, event: assemble) }

    it "returns full detail when the connection is not anonymized" do
      settings

      call_tool("participants_search", params: { "query" => "kim" }, as: auth)

      person = json["participants"].sole
      expect(person["name"]).to eq("Kim Doe")
      expect(person["email"]).to eq("kim@example.com")
    end

    it "returns initials and strips contact details when it is" do
      settings.anonymize!(:consent)

      call_tool("participants_search", params: { "query" => "kim" }, as: auth)

      person = json["participants"].sole
      expect(person["name"]).to eq("K.D.")
      expect(person["legal_name"]).to eq("K.D.")
      expect(person["email"]).to eq("[redacted]")
    end

    it "still returns non-identifying event data" do
      settings.anonymize!(:consent)

      call_tool("events_show", params: { "event_id" => assemble.id }, as: auth)

      expect(tool_response).to be_success
      expect(json["name"]).to eq("Assemble")
    end

    it "refuses write tools and explains how to lift it" do
      settings.anonymize!(:consent)

      call_tool("participants_update",
        params: { "participant_id" => participant.id, "preferred_name" => "Kimmy" }, as: auth)

      expect(tool_response).to be_error
      expect(tool_response).to include_text("anonymized")
      expect(tool_response).to include_text("Profile → Connections")
      expect(participant.reload.preferred_name).not_to eq("Kimmy")
    end
  end

  # Every read tool, on one connection with both restrictions, so a new or
  # changed one that builds its own names or event list is caught here.
  describe "a connection limited to one event and anonymized" do
    let(:participant) do
      create(:participant, legal_first_name: "Marlow", legal_last_name: "Quill", preferred_name: "Mazzy", email: "marlow@example.com",
        phone: "+12025550123", public_profile_enabled: true, public_profile_slug: "marlow-quill")
    end
    let!(:registration) { create(:participant_event, participant: participant, event: assemble, status: :awaiting_guardian) }
    let!(:excluded_registration) { create(:participant_event, participant: participant, event: undercity) }
    let(:guardian) { create(:guardian, legal_first_name: "Wrenna", legal_last_name: "Quill", email: "wrenna@example.com") }
    let(:change_request) do
      RegistrationChangeRequest.create!(participant_event: registration, requested_by: create(:user), kind: :guardian,
        staff_audience: :event_admin, requested_changes: {
          "legal_first_name" => "Tamsin", "legal_last_name" => "Brook", "email" => "tamsin@example.com", "relationship" => "parent"
        })
    end
    let(:all_scopes_auth) do
      scopes = "events:read participants:read groups:read medical:read safeguarding:read messages:read tickets:read"
      token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id, scopes: scopes)
      Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)
    end

    before do
      user.update!(name: "Odalys Finch", email: "odalys@example.com")
      settings.narrow_events!([ assemble.id ])
      settings.anonymize!(:consent)
      create(:guardian_participant_event, participant_event: registration, guardian: guardian, is_primary_guardian: true)
    end

    def read_calls
      event = { "event_id" => assemble.id }
      person = { "participant_id" => participant.id }
      registered = { "participant_event_id" => registration.id }
      group = create(:group, event: assemble)
      create(:group_membership, group: group, participant_event: registration)
      room = assemble.main_rooming_context.rooms.create!(name: "101", capacity: 2)
      RoomAssignment.create!(room: room, participant_event: registration)
      typed = "Wrenna Quill lives at 12 Osier Row"
      Medical.create!(participant_event: registration, allergies: "Peanuts", emergency_action_plan: typed, additional_notes: typed,
        last_updated_by: user)
      Dietary.create!(participant_event: registration, intolerances: "Lactose", notes: typed)
      Accessibility.create!(participant_event: registration, **%i[mobility_needs sensory_needs communication_needs other_needs
        religious_practices neurodivergent_notes distance_limitations unavailable_times].index_with { typed })
      SafeguardingInfo.create!(participant_event: registration, authorized_pickup_adults: "Wrenna Quill, +12025550123",
        high_support_notes: "Ask Wrenna", other_instructions: "Call Tamsin first")
      participant.update!(engagement_notes: "Sticks with Tamsin")
      EmergencyContact.create!(participant_event: registration, name: "Tamsin Brook", phone: "+12025550123", email: "tamsin@example.com", relationship: "aunt")
      Accommodation.create!(participant_event: registration, roommate_preferences: "Tamsin Brook", roommate_exclusions: "Odalys Finch", notes: "Tamsin asked",
        accessibility_needs: typed, gender_identity: "other", gender_identity_other: typed, assigned_room: "With Tamsin")
      registration.travels.create!(direction: "inbound", mode: "car", origin_address: "12 Quill Lane", carrier: "Wrenna's car", notes: "Wrenna Quill is driving")
      registration.travels.create!(direction: "outbound", mode: "other", other_details: "Collected by Tamsin Brook")
      # The travel calendar lists completed registrations only.
      registration.update_columns(status: "complete")
      Note.create!(event: assemble, participant_event: registration, author: user, body: "Arriving late.", note_type: "logistical")
      incident = create(:incident, event: assemble, reported_by: user)
      message = assemble.messages.create!(audience: "all_attendees", channels: [ "email" ], subject: "Hello {{first_name}}", body: "Hello {{first_name}}", status: "draft", sent_by_user: user)
      message.message_deliveries.create!(participant_event: registration, status: :failed, channel: "sms",
        recipient_phone: participant.phone, error_message: "Failed to reach #{participant.phone}")
      Scan.create!(participant_event: registration, scan_context: assemble.scan_contexts.first, user: user, scanned_at: Time.current)
      assemble.event_volunteers.create!(user: create(:user, name: "Tamsin Brook", email: "tamsin@example.com"))
      ticket = Ticket.create!(channel: "sms", phone_number: "+12025550123", status: "open", event: assemble, assigned_to: user)

      {
        "me_show" => {}, "links_patterns" => {}, "links_participant" => person,
        "events_index" => {}, "events_show" => event,
        "participants_search" => { "query" => "marlow" }, "participants_show" => person,
        "participant_events_index" => event, "participant_events_show" => registered, "participant_events_travel" => registered,
        "participant_events_accommodation" => registered, "participant_events_guardians" => registered,
        "participant_events_consents" => registered,
        "change_requests_index" => event, "change_requests_show" => { "change_request_id" => change_request.id },
        "groups_index" => event, "groups_show" => { "group_id" => group.id }, "rooming_overview" => event,
        "travel_index" => event, "safeguarding_show" => registered,
        "medical_show" => registered, "notes_index" => registered,
        "incidents_index" => event, "incidents_show" => { "incident_id" => incident.id },
        "messages_index" => event, "messages_show" => { "message_id" => message.id },
        "messages_options" => event, "messages_preview" => { "message_id" => message.id },
        "scans_contexts" => event, "scans_index" => event,
        "staff_index" => event, "staff_volunteers" => event,
        "staff_ticket_assignees" => { "ticket_id" => ticket.id },
        "tickets_index" => {}, "tickets_show" => { "ticket_id" => ticket.id }
      }
    end

    it "gets no real name, contact detail or excluded event from any read tool" do
      # Every tool answers a global admin, so nothing passes by being refused.
      user.update!(global_role: "global_admin")
      calls = read_calls
      read_tools = Toolchest.router.toolbox_classes.flat_map { |toolbox| toolbox.tool_definitions.values }
        .select { |tool| tool.access_level == :read }.map(&:tool_name)
      expect(calls.keys).to match_array(read_tools)

      calls.each do |tool, params|
        call_tool(tool, params: params, as: all_scopes_auth)

        expect(tool_response).to be_success, "#{tool}: #{tool_response.text}"
        leaked = [ /marlow/i, /quill/i, /mazzy/i, /wrenna/i, /tamsin/i, /brook/i, /odalys/i, /finch/i, /osier/i, /@example\.com/, /2025550123/, /undercity/i ]
          .select { |detail| tool_response.text.match?(detail) }
        expect(leaked).to eq([]), "#{tool} returned #{leaked.inspect}"
        # What anonymized medical access is for.
        expect(tool_response.text).to include("Peanuts", "Lactose") if tool == "medical_show"
      end
    end

    it "finds someone by their whole name, but doesn't confirm part of one or an email" do
      [ "marlow", "Marlow Quill", "mazzy quill" ].each do |name|
        call_tool("participants_search", params: { "query" => name }, as: auth)
        expect(json["participants"].map { |p| p["id"] }).to eq([ participant.id ]), name
      end

      [ "mar", "m", "marlow@example.com", "%" ].each do |guess|
        call_tool("participants_search", params: { "query" => guess }, as: auth)
        expect(json["participants"]).to eq([]), guess
      end
    end

    it "returns an id whose digits look like a phone number, so it can be opened" do
      person = create(:participant, id: "12345678-abcd-4abc-8abc-123456789012", legal_first_name: "Thistle")
      create(:participant_event, participant: person, event: assemble)

      call_tool("participants_search", params: { "query" => "thistle" }, as: auth)
      expect(json["participants"].sole["id"]).to eq(person.id)

      call_tool("participants_show", params: { "participant_id" => json["participants"].sole["id"] }, as: auth)
      expect(tool_response).to be_success
    end

    it "doesn't link a participant registered only at an excluded event" do
      registration.destroy!

      call_tool("links_participant", params: { "participant_id" => participant.id }, as: auth)

      expect(tool_response).to be_error
      expect(tool_response.text).not_to match(/quill|undercity/i)
    end
  end

  it "gives an unrestricted connection real names, profile links and every event" do
    participant = create(:participant, preferred_name: "Marlow", legal_first_name: "Marlow", legal_last_name: "Quill", public_profile_enabled: true,
      public_profile_slug: "marlow-quill")
    [ assemble, undercity ].each { |event| create(:participant_event, participant: participant, event: event) }

    call_tool("links_participant", params: { "participant_id" => participant.id }, as: auth)
    expect(json).to include("name" => "Marlow Quill", "public_profile_url" => end_with("/p/marlow-quill"))
    expect(json["registrations"].map { |r| r["event"] }).to contain_exactly("Assemble", "Undercity")

    call_tool("me_show", as: auth)
    expect(json["events"].map { |e| e["name"] }).to contain_exactly("Assemble", "Undercity")
  end

  describe "me_anonymize" do
    it "turns anonymization on for the connection" do
      settings

      call_tool("me_anonymize", params: { "confirm" => true }, as: auth)

      expect(tool_response).to be_success
      expect(json["changed"]).to be(true)
      expect(settings.reload).to be_anonymize
      expect(settings.anonymize_enabled_by).to eq("mcp")
    end

    it "creates settings for a connection that predates them" do
      expect { call_tool("me_anonymize", params: { "confirm" => true }, as: auth) }
        .to change(McpConnectionSetting, :count).by(1)

      expect(McpConnectionSetting.for(application.id, user)).to be_anonymize
    end

    it "needs confirmation" do
      settings

      call_tool("me_anonymize", params: { "confirm" => false }, as: auth)

      expect(tool_response).to be_error
      expect(settings.reload).not_to be_anonymize
    end

    # It's the one write an anonymized connection may still make — otherwise the
    # read-only rule would stop the ratchet from being re-affirmed.
    it "stays callable on an already-anonymized connection and cannot turn it off" do
      settings.anonymize!(:consent)

      call_tool("me_anonymize", params: { "confirm" => true }, as: auth)

      expect(tool_response).to be_success
      expect(json["changed"]).to be(false)
      expect(settings.reload).to be_anonymize
    end

    it "reports the connection's restrictions from me_show" do
      settings.narrow_events!([ assemble.id ])
      settings.anonymize!(:dashboard)

      call_tool("me_show", as: auth)

      expect(json["connection"]).to include(
        "anonymized" => true, "writes_allowed" => false, "event_scope" => [ "Assemble" ]
      )
    end
  end
end
