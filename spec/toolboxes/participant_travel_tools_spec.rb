require "rails_helper"

# participant_events_travel / update_travel / accommodation / update_accommodation,
# through the router with the real policies.
RSpec.describe ParticipantEventsToolbox, type: :toolbox do
  let(:event) { create(:event, timezone: "America/New_York") }
  let(:registration) { create(:participant_event, event: event) }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Fictional Client", redirect_uri: "https://client.example.com/callback")
  end

  before { Current.reset }
  after { Current.reset }

  def auth_for(role, on: event)
    @auths ||= {}
    @auths[[ role, on ]] ||= begin
      user = create(:event_role_assignment, event: on, user: create(:user), role: role).user
      token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id,
        scopes: "participants:read participants:write")
      Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)
    end
  end

  def call_as(role, tool, on: event, **params)
    Current.reset
    call_tool("participant_events_#{tool}", params: { "participant_event_id" => registration.id, **params }.deep_stringify_keys,
      as: auth_for(role, on: on))
    JSON.parse(tool_response.text) if tool_response.success?
  end

  def limit_connection_to(role, other_event)
    McpConnectionSetting.create!(application: application, resource_owner_id: auth_for(role).resource_owner.id.to_s)
      .narrow_events!([ other_event.id ])
  end

  let(:flight) do
    { flight_code: "BA178", departure_airport: "jfk", arrival_airport: "LHR",
      departure_time: "2027-07-15T08:00", arrival_time: "2027-07-15T20:00", confirmation_code: "ABC123" }
  end

  def create_flight(**extra)
    call_as("ops", "update_travel", direction: "inbound", mode: "plane", legs: [ flight.merge(extra) ])
    expect(tool_response).to be_success, tool_response.text
    registration.reload.travel_inbound
  end

  describe "index" do
    it "pages through every registration once" do
      created = Array.new(3) { create(:participant_event, event: event).id } << registration.id
      ids = []
      offset = 0
      while offset
        call_tool("participant_events_index", params: { "event_id" => event.id, "limit" => 2, "offset" => offset }, as: auth_for("ops"))
        page = JSON.parse(tool_response.text)
        expect(page["total"]).to eq(4)
        ids += page["registrations"].map { |row| row["participant_event_id"] }
        offset = page["next_offset"]
      end
      expect(ids).to match_array(created)
    end

    it "refuses a status it doesn't know instead of listing nothing" do
      call_tool("participant_events_index", params: { "event_id" => event.id, "status" => "completed" }, as: auth_for("ops"))
      expect(tool_response).to be_error
      expect(tool_response).to include_text("status must be one of")
    end
  end

  describe "update_travel" do
    it "adds a flight, reading its times at each airport, and audits it" do
      travel = nil
      expect { travel = create_flight }.to change(AuditLog, :count).by(1)

      leg = travel.travel_legs.sole
      expect(leg).to have_attributes(departure_airport: "JFK", position: 0,
        departure_time: Time.utc(2027, 7, 15, 12), arrival_time: Time.utc(2027, 7, 15, 19))

      log = AuditLog.order(:created_at).last
      expect(log).to have_attributes(action: "update_travel", record: travel, event: event)
      expect(log.metadata).to include("tool" => "update_travel", "source" => "mcp")
      expect(log.changed_fields["travel_legs"].last.first).to include("flight_code" => "BA178", "confirmation_code" => "[REDACTED]")

      read = call_as("ops", "travel")["travel"].sole
      expect(read["legs"].sole).to include("leg_id" => leg.id, "departure_time_local" => "2027-07-15T08:00",
        "departure_time_zone" => "America/New_York", "arrival_time_local" => "2027-07-15T20:00", "arrival_time_zone" => "Europe/London")
    end

    it "changes only what was passed on a leg, keeping its times" do
      travel = create_flight
      leg = travel.travel_legs.sole
      call_as("ops", "update_travel", direction: "inbound", legs: [ { leg_id: leg.id, flight_code: "BA179" } ])

      expect(tool_response).to be_success, tool_response.text
      expect(leg.reload).to have_attributes(flight_code: "BA179", confirmation_code: "ABC123",
        departure_time: Time.utc(2027, 7, 15, 12), arrival_time: Time.utc(2027, 7, 15, 19))
      expect(AuditLog.where(action: "update_travel").count).to eq(2)
    end

    it "reads the ticket's time in the new airport's zone when only the airport changes" do
      leg = create_flight.travel_legs.sole
      call_as("ops", "update_travel", direction: "inbound", legs: [ { leg_id: leg.id, departure_airport: "ORD" } ])

      expect(leg.reload).to have_attributes(departure_time: Time.utc(2027, 7, 15, 13), departure_time_zone: "America/Chicago")
    end

    it "keeps unlisted legs, adds new ones at the end and removes on request" do
      first = create_flight.travel_legs.sole
      onward = { flight_code: "BA456", departure_airport: "LHR", arrival_airport: "CDG",
        departure_time: "2027-07-15T22:00", arrival_time: "2027-07-16T00:20" }
      body = call_as("ops", "update_travel", direction: "inbound", legs: [ onward ])
      expect(body["travel"]["legs"].map { |leg| leg["flight_code"] }).to eq(%w[BA178 BA456])

      body = call_as("ops", "update_travel", direction: "inbound", legs: [ { leg_id: first.id, remove: true } ])
      expect(body["travel"]["legs"].map { |leg| leg["flight_code"] }).to eq(%w[BA456])
    end

    it "asks for a zone it can't work out, and saves nothing" do
      call_as("ops", "update_travel", direction: "inbound", mode: "plane", legs: [ flight.merge(departure_airport: "ZZZ") ])
      expect(tool_response).to be_error
      expect(tool_response).to include_text("time zone")
      expect(registration.reload.travel_inbound).to be_nil

      create_flight(departure_airport: "ZZZ", departure_time_zone: "America/New_York")
    end

    it "refuses a leg from someone else's travel, a bad zone, a bad time and an empty leg" do
      other = create(:participant_event, event: event).travels.create!(direction: "inbound", mode: "plane")
      foreign = other.travel_legs.create!(position: 0, flight_code: "X1", departure_airport: "JFK", arrival_airport: "LHR",
        departure_time: Time.utc(2027, 7, 15, 12), arrival_time: Time.utc(2027, 7, 15, 19))
      create_flight

      [ { leg_id: foreign.id, remove: true }, flight.merge(departure_time_zone: "Mars/Base"),
        flight.merge(arrival_time: "2027-07-15"), { confirmation_code: "X" } ].each do |leg|
        call_as("ops", "update_travel", direction: "inbound", legs: [ leg ])
        expect(tool_response).to be_error, leg.inspect
      end
      expect(foreign.reload).to be_persisted
      expect(registration.reload.travel_inbound.travel_legs.count).to eq(1)
    end

    it "reads train times on the event's clock and leaves the rest alone" do
      call_as("ops", "update_travel", direction: "outbound", mode: "train", notes: "Quiet coach",
        train_departure_station: "Penn Station", train_arrival_station: "Boston South", departure_time: "2027-07-20T10:00",
        arrangement_status: "confirmed")
      expect(tool_response).to be_success, tool_response.text
      travel = registration.reload.travel_outbound
      expect(travel.departure_time).to eq(Time.utc(2027, 7, 20, 14))

      call_as("ops", "update_travel", direction: "outbound", departure_time: "2027-02-31T10:00")
      expect(tool_response).to be_error

      call_as("ops", "update_travel", direction: "outbound", notes: "", carrier: nil, train_arrival_station: "Boston Back Bay")
      expect(travel.reload).to have_attributes(notes: "", departure_time: Time.utc(2027, 7, 20, 14), train_arrival_station: "Boston Back Bay")
      expect(registration.reload.travel_inbound).to be_nil
    end

    it "refuses a local time the clocks skip, on a leg or a train" do
      # New York goes forward at 02:00 on 14 March 2027.
      call_as("ops", "update_travel", direction: "inbound", mode: "plane",
        legs: [ flight.merge(departure_time: "2027-03-14T02:15", arrival_time: "2027-03-14T14:00") ])
      expect(tool_response).to be_error
      expect(tool_response).to include_text("doesn't exist in America/New_York")

      call_as("ops", "update_travel", direction: "inbound", mode: "train", departure_time: "2027-03-14T02:15")
      expect(tool_response).to be_error
      expect(registration.reload.travels).to be_empty
    end

    it "asks for the offset of a local time that comes round twice" do
      # New York goes back at 02:00 on 7 November 2027.
      twice = flight.merge(departure_time: "2027-11-07T01:30", arrival_time: "2027-11-07T14:00")
      call_as("ops", "update_travel", direction: "inbound", mode: "plane", legs: [ twice ])
      expect(tool_response).to be_error
      expect(tool_response).to include_text("2027-11-07T01:30-05:00")

      leg = create_flight(**twice, departure_time: "2027-11-07T01:30-05:00").travel_legs.sole
      expect(leg.departure_time).to eq(Time.utc(2027, 11, 7, 6, 30))

      # Sending the same airport back isn't a move, so the moment stays.
      call_as("ops", "update_travel", direction: "inbound", legs: [ { leg_id: leg.id, departure_airport: "JFK", flight_code: "BA179" } ])
      expect(tool_response).to be_success, tool_response.text
      expect(leg.reload).to have_attributes(flight_code: "BA179", departure_time: Time.utc(2027, 11, 7, 6, 30))
    end

    it "refuses to move a stored leg time onto a clock that skips it" do
      leg = create_flight(departure_airport: "PHX", departure_time: "2027-03-14T02:15", arrival_time: "2027-03-14T20:00").travel_legs.sole
      call_as("ops", "update_travel", direction: "inbound", legs: [ { leg_id: leg.id, departure_airport: "JFK" } ])
      expect(tool_response).to be_error
      expect(leg.reload).to have_attributes(departure_airport: "PHX", departure_time: Time.utc(2027, 3, 14, 9, 15))
    end

    describe "on a journey saved before time zones were kept" do
      let(:departure) { Time.utc(2027, 7, 15, 8) }
      let(:arrival) { Time.utc(2027, 7, 15, 11) }
      let!(:travel) do
        registration.travels.create!(direction: "inbound", mode: "train").tap do |travel|
          travel.update_columns(times_in_event_zone: false, departure_time: departure, arrival_time: arrival)
        end
      end

      it "refuses to change one time, which would move the other" do
        [ { arrival_time: "2027-07-15T12:00" }, { arrival_time: "" },
          { arrival_time: "2027-07-15T12:00", departure_time: "2027-07-15T08:00:00Z" } ].each do |change|
          call_as("ops", "update_travel", direction: "inbound", **change)
          expect(tool_response).to be_error, change.inspect
          expect(tool_response).to include_text("departure_time (now 2027-07-15T08:00)")
        end
        expect(travel.reload).to have_attributes(departure_time: departure, arrival_time: arrival, times_in_event_zone: false)
      end

      it "takes both together, and leaves them alone when neither is passed" do
        call_as("ops", "update_travel", direction: "inbound", notes: "Quiet coach")
        expect(travel.reload).to have_attributes(notes: "Quiet coach", departure_time: departure, arrival_time: arrival)

        call_as("ops", "update_travel", direction: "inbound", departure_time: "2027-07-15T08:00", arrival_time: "2027-07-15T12:00")
        expect(tool_response).to be_success, tool_response.text
        expect(travel.reload).to have_attributes(departure_time: Time.utc(2027, 7, 15, 12), arrival_time: Time.utc(2027, 7, 15, 16))
      end
    end

    it "refuses booleans, legs, positions and choices it would have to guess at, saving nothing" do
      leg = create_flight.travel_legs.sole
      [ { is_unaccompanied_minor: "flase" }, { is_unaccompanied_minor: "" }, { arrangement_status: "" }, { mode: "boat" },
        { legs: { leg_id: leg.id, remove: true } }, { legs: [ "BA178" ] },
        { legs: [ { leg_id: leg.id, remove: "no" } ] }, { legs: [ { leg_id: leg.id, position: "first" } ] } ].each do |change|
        call_as("ops", "update_travel", direction: "inbound", **change)
        expect(tool_response).to be_error, change.inspect
      end
      expect(registration.reload.travel_inbound).to have_attributes(is_unaccompanied_minor: false, travel_legs: [ leg ])

      call_as("ops", "update_travel", direction: "inbound", is_unaccompanied_minor: "true", legs: [ { leg_id: leg.id, remove: "false", position: 2 } ])
      expect(tool_response).to be_success, tool_response.text
      expect(registration.reload.travel_inbound).to be_is_unaccompanied_minor
      expect(leg.reload.position).to eq(2)
    end

    it "logs that a booking reference changed, without either one" do
      leg = create_flight.travel_legs.sole
      expect {
        call_as("ops", "update_travel", direction: "inbound", legs: [ { leg_id: leg.id, confirmation_code: "XYZ789" } ])
      }.to change(AuditLog, :count).by(1)

      log = AuditLog.order(:created_at).last
      expect(log.changed_fields).to have_key("travel_legs")
      expect(log.metadata["confirmation_code_changed_on"]).to eq([ leg.id ])
      expect(log.attributes.to_s).not_to match(/ABC123|XYZ789/)
    end

    it "keeps typed text out of the log" do
      call_as("ops", "update_travel", direction: "inbound", mode: "other", other_details: "Driven by Wrenna Quill",
        carrier: "Wrenna's car", notes: "From 12 Quill Lane")
      expect(tool_response).to be_success, tool_response.text

      log = AuditLog.order(:created_at).last
      expect(log.changed_fields).to include("mode" => [ nil, "other" ], "notes" => "[REDACTED]", "other_details" => "[REDACTED]")
      expect(log.attributes.to_s).not_to match(/wrenna|quill/i)
    end

    it "holds a confirmed journey to the model's rules" do
      call_as("ops", "update_travel", direction: "inbound", mode: "train", arrangement_status: "confirmed")
      expect(tool_response).to be_error
      expect(registration.reload.travels).to be_empty
    end

    it "keeps the pickup address from limited staff, who can't write it either" do
      call_as("ops", "update_travel", direction: "inbound", mode: "car", origin_address: "1 Fictional Street")
      expect(call_as("ops", "travel")["travel"].sole["origin_address"]).to eq("1 Fictional Street")
      expect(call_as("limited", "travel")["travel"].sole).not_to have_key("origin_address")

      call_as("limited", "update_travel", direction: "inbound", origin_address: "")
      expect(tool_response).to be_error
      body = call_as("limited", "update_travel", direction: "inbound", notes: "Late")
      expect(body["travel"]).not_to have_key("origin_address")
      expect(registration.reload.travel_inbound).to have_attributes(origin_address: "1 Fictional Street", notes: "Late")
    end

    it "clears the travel calendar's cache" do
      registration
      expect(TravelCalendar::JourneyCache).to receive(:clear_event_ids).with([ event.id ]).at_least(:once).and_call_original
      create_flight
    end

    it "refuses safeguarding leads, other events' staff and connections scoped elsewhere" do
      call_as("safeguarding_lead", "update_travel", direction: "inbound", notes: "x")
      expect(tool_response).to be_error
      call_as("event_admin", "update_travel", on: create(:event), direction: "inbound", notes: "x")
      expect(tool_response).to be_error

      limit_connection_to("ops", create(:event))
      call_as("ops", "update_travel", direction: "inbound", notes: "x")
      expect(tool_response).to be_error
      expect(tool_response).to include_text("scoped to")
      expect(registration.reload.travels).to be_empty
    end
  end

  describe "update_accommodation" do
    before { registration.create_accommodation!(gender_identity: "trans_male", roommate_exclusions: "Someone", assigned_room: "4B") }

    it "changes only what was passed and audits it" do
      body = nil
      expect {
        body = call_as("limited", "update_accommodation", check_in_date: "2027-07-15", preferred_roommate_genders: [ "any" ], notes: nil)
      }.to change(AuditLog, :count).by(1)

      expect(body["accommodation"]).to include("check_in_date" => "2027-07-15", "gender_identity" => "trans_male",
        "roommate_exclusions" => "Someone", "assigned_room" => "4B", "preferred_roommate_genders" => [ "any" ])
      expect(AuditLog.order(:created_at).last).to have_attributes(record: registration.reload.accommodation, event: event)
    end

    it "refuses dates it can't read or that run backwards" do
      call_as("ops", "update_accommodation", check_in_date: "2027-07-15", check_out_date: "2027-07-18")
      [ { check_in_date: "15/07/2027" }, { check_out_date: "2027-07-14" }, { check_out_date: "2027-02-30" },
        { gender_identity: "unknown" }, { preferred_roommate_genders: [ "nobody" ] }, {} ].each do |change|
        call_as("ops", "update_accommodation", **change)
        expect(tool_response).to be_error, change.inspect
      end
      expect(registration.reload.accommodation).to have_attributes(check_in_date: Date.new(2027, 7, 15), check_out_date: Date.new(2027, 7, 18))
    end

    it "refuses a boolean or roommate list it would have to guess at" do
      [ { rooming_exempt: "yes" }, { rooming_exempt: "" }, { preferred_roommate_genders: "male" },
        { preferred_roommate_genders: [ "" ] } ].each do |change|
        call_as("ops", "update_accommodation", **change)
        expect(tool_response).to be_error, change.inspect
      end
      expect(registration.reload.accommodation).to have_attributes(rooming_exempt: false, preferred_roommate_genders: [])
    end

    it "clears what the description says it clears" do
      call_as("ops", "update_accommodation", check_in_date: "2027-07-15", preferred_roommate_genders: [ "any" ])
      call_as("ops", "update_accommodation", check_in_date: "", gender_identity: "", roommate_exclusions: "", preferred_roommate_genders: [])
      expect(tool_response).to be_success, tool_response.text
      expect(registration.reload.accommodation).to have_attributes(check_in_date: nil, gender_identity: nil,
        roommate_exclusions: "", preferred_roommate_genders: [])
    end

    it "keeps typed text out of the log" do
      call_as("ops", "update_accommodation", roommate_preferences: "Wrenna Quill", accessibility_needs: "Lives at 12 Quill Lane",
        notes: "Wrenna asked", gender_identity_other: "Quillish")

      log = AuditLog.order(:created_at).last
      expect(log.changed_fields.keys).to match_array(%w[roommate_preferences accessibility_needs notes gender_identity_other])
      expect(log.attributes.to_s).not_to match(/wrenna|quill/i)
    end

    it "is refused while accommodation is off for the event" do
      event.update!(accommodation_enabled: false)
      call_as("ops", "update_accommodation", notes: "x")
      expect(tool_response).to be_error
      expect(tool_response).to include_text("disabled")
    end

    it "refuses safeguarding leads, who may still read it, and connections scoped elsewhere" do
      call_as("safeguarding_lead", "update_accommodation", notes: "x")
      expect(tool_response).to be_error
      expect(call_as("safeguarding_lead", "accommodation")["accommodation"]["roommate_exclusions"]).to eq("Someone")

      limit_connection_to("ops", create(:event))
      call_as("ops", "update_accommodation", notes: "x")
      expect(tool_response).to be_error
      expect(registration.reload.accommodation.notes).to be_nil
    end
  end
end
