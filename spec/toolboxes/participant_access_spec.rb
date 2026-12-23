require "rails_helper"

# Through the real MCP router and policies: which staff see an event's
# participants, and which may change them. MCP lets in anyone with an admin
# role on some event, so what they hold on *this* event has to decide.
RSpec.describe "Participant access over MCP", type: :toolbox do
  let(:event) { create(:event, name: "Assemble") }
  let(:elsewhere) { create(:event, name: "Undercity") }
  let(:participant) do
    create(:participant, legal_first_name: "Marlow", legal_last_name: "Quill", email: "marlow@example.com",
                         phone: "+12025550123", city: "Exampleton", date_of_birth: Date.new(2010, 4, 5))
  end
  let!(:registration) { create(:participant_event, event: event, participant: participant, status: :in_progress) }

  # Read-only here, with the role elsewhere that opens MCP.
  let(:read_only) { staff("read_only").tap { |user| assign(user, "ops", elsewhere) } }

  def assign(user, role, on) = create(:event_role_assignment, user: user, event: on, role: role)

  def staff(role) = create(:user).tap { |user| assign(user, role, event) }

  def series_member
    series = create(:event_series)
    event.update!(event_series: series)
    create(:series_role_assignment, event_series: series).user
  end

  let(:application) { Toolchest::OauthApplication.create!(name: "Poke", redirect_uri: "https://poke.example.com/callback") }

  def call_as(user, tool, **params)
    token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id,
      scopes: "participants:read participants:write groups:read")
    call_tool(tool, params: params.stringify_keys,
      as: Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token))
    Current.reset
    tool_response
  end

  def json = JSON.parse(tool_response.text)

  describe "seeing an event's participants" do
    let(:group) { create(:group, event: event).tap { |group| create(:group_membership, group: group, participant_event: registration) } }

    before do
      room = event.main_rooming_context.rooms.create!(name: "101", capacity: 2)
      RoomAssignment.create!(room: room, participant_event: registration)
    end

    def event_tools
      { "participant_events_index" => { event_id: event.id }, "rooming_overview" => { event_id: event.id },
        "groups_index" => { event_id: event.id }, "groups_show" => { group_id: group.id } }
    end

    it "is refused to read-only staff on the event, rooms and groups included" do
      global_read_only = create(:user, global_role: "read_only")

      [ read_only, global_read_only ].each do |user|
        event_tools.each do |tool, params|
          response = call_as(user, tool, **params)

          expect(response).to be_error, tool
          expect(response.text).not_to include("Marlow")
        end
      end
    end

    it "is open to every role that works with participants, and to series members" do
      users = %w[event_admin ops limited safeguarding_lead].map { |role| staff(role) }
      users << series_member

      users.each do |user|
        event_tools.each { |tool, params| expect(call_as(user, tool, **params)).to be_success, tool }
        call_as(user, "rooming_overview", event_id: event.id)
        expect(json["rooms"].sole["occupants"].sole["name"]).to eq("Marlow Quill")
      end
    end

    it "leaves a read-only event's participants out of search and profiles" do
      call_as(read_only, "participants_search", query: "marlow")
      expect(json["participants"]).to eq([])

      expect(call_as(read_only, "participants_search", query: "marlow", event_id: event.id)).to be_error
      expect(call_as(read_only, "participants_show", participant_id: participant.id)).to be_error
      expect(call_as(read_only, "links_participant", participant_id: participant.id)).to be_error
    end

    it "shows someone registered for both events only through the one worked on" do
      create(:participant_event, event: elsewhere, participant: participant)

      call_as(read_only, "participants_show", participant_id: participant.id)

      expect(json["registrations"].map { |r| r["event"] }).to eq([ "Undercity" ])
      expect(call_as(read_only, "participants_search", query: "marlow", event_id: event.id)).to be_error
    end

    it "lets event staff and series members search and open them" do
      [ staff("ops"), series_member ].each do |user|
        call_as(user, "participants_search", query: "marlow", event_id: event.id)
        expect(json["participants"].sole["name"]).to eq("Marlow Quill")

        call_as(user, "participants_show", participant_id: participant.id)
        expect(json["registrations"].sole["event"]).to eq("Assemble")
      end
    end
  end

  describe "changing a participant's details" do
    def rename_as(user) = call_as(user, "participants_update", participant_id: participant.id, legal_first_name: "Renamed", email: "new@example.com")

    it "is refused to roles that can't edit participants, whatever they hold elsewhere" do
      safeguarding_lead = staff("safeguarding_lead")
      both = staff("safeguarding_lead").tap { |user| assign(user, "event_admin", elsewhere) }

      [ safeguarding_lead, both, read_only ].each do |user|
        expect(rename_as(user)).to be_error
        expect(participant.reload).to have_attributes(legal_first_name: "Marlow", email: "marlow@example.com")
      end
    end

    it "is refused to the participant themself when their only staff role can't edit" do
      safeguarding_lead = staff("safeguarding_lead")
      participant.update_columns(user_id: safeguarding_lead.id)

      expect(rename_as(safeguarding_lead)).to be_error
      expect(participant.reload.legal_first_name).to eq("Marlow")
    end

    it "is refused when the event it may be done through is outside the connection" do
      create(:participant_event, event: elsewhere, participant: participant)
      user = staff("safeguarding_lead").tap { |lead| assign(lead, "ops", elsewhere) }
      McpConnectionSetting.create!(application: application, resource_owner_id: user.id.to_s).narrow_events!([ event.id ])

      expect(rename_as(user)).to be_error
      expect(participant.reload.legal_first_name).to eq("Marlow")
    end

    it "is open to event admins, ops, limited staff, series members and global admins" do
      users = %w[event_admin ops limited].map { |role| staff(role) }
      users << series_member << create(:user, global_role: "global_admin")

      users.each do |user|
        participant.update!(legal_first_name: "Marlow")
        expect(rename_as(user)).to be_success
        expect(participant.reload.legal_first_name).to eq("Renamed")
      end
    end
  end

  describe "running a registration" do
    # Staff at another event, and an ordinary participant at this one.
    let(:participant_who_staffs_elsewhere) do
      create(:user).tap do |user|
        assign(user, "event_admin", elsewhere)
        participant.update_columns(user_id: user.id)
      end
    end

    def set_status_as(user, status) = call_as(user, "participant_events_set_status", participant_event_id: registration.id, status: status)

    def check_in_as(user) = call_as(user, "participant_events_check_in", participant_event_id: registration.id)

    it "doesn't let a participant reinstate, withdraw or check in themself" do
      expect(set_status_as(participant_who_staffs_elsewhere, "withdrawn")).to be_error
      expect(registration.reload.status).to eq("in_progress")

      registration.transition_to!(:withdrawn, cause: :withdrawn)
      expect(set_status_as(participant_who_staffs_elsewhere, "in_progress")).to be_error
      expect(registration.reload.status).to eq("withdrawn")

      expect(check_in_as(participant_who_staffs_elsewhere)).to be_error
      expect(registration.scans.count).to eq(0)
    end

    it "is refused to read-only staff" do
      expect(set_status_as(read_only, "withdrawn")).to be_error
      expect(check_in_as(read_only)).to be_error
      expect(registration.reload.status).to eq("in_progress")
      expect(registration.scans.count).to eq(0)
    end

    it "lets the event's own staff withdraw and reinstate, and check people in" do
      [ staff("event_admin"), staff("ops"), staff("limited"), series_member ].each do |user|
        expect(set_status_as(user, "withdrawn")).to be_success
        expect(registration.reload.status).to eq("withdrawn")
        expect(set_status_as(user, "in_progress")).to be_success
        expect(registration.reload.status).to eq("in_progress")
        expect { check_in_as(user) }.to change { registration.scans.count }.by(1)
      end
    end

    it "lets a safeguarding lead check people in, as the scanner does, but not withdraw them" do
      lead = staff("safeguarding_lead")

      expect(check_in_as(lead)).to be_success
      expect(set_status_as(lead, "withdrawn")).to be_error
      expect(registration.reload.status).to eq("in_progress")
    end
  end

  describe "a registration's guardian contact details" do
    before do
      guardian = create(:guardian, email: "wrenna@example.com", phone: "+12025550188")
      create(:guardian_participant_event, participant_event: registration, guardian: guardian)
    end

    def guardians_as(user) = call_as(user, "participant_events_guardians", participant_event_id: registration.id)

    it "are hidden from limited staff on the event, whatever they hold elsewhere" do
      limited = staff("limited").tap { |user| assign(user, "event_admin", elsewhere) }

      expect(guardians_as(limited)).to be_error
      expect(tool_response.text).not_to include("wrenna@example.com", "2025550188")
    end

    it "are open to the event's other roles" do
      [ staff("event_admin"), staff("ops"), staff("safeguarding_lead") ].each do |user|
        expect(guardians_as(user)).to be_success
        expect(json["guardians"].sole).to include("email" => "wrenna@example.com", "phone" => "+12025550188")
      end
    end
  end

  it "keeps staff from changing, or approving a change to, the guardian on their own registration" do
    admin = staff("event_admin")
    participant.update!(user: admin)
    link = create(:guardian_participant_event, participant_event: registration, guardian: create(:guardian, email: "wrenna@example.com"))
    request = RegistrationChangeRequest.create!(participant_event: registration, requested_by: admin, kind: :guardian,
      staff_audience: :event_admin, requested_changes: { "email" => "new@example.com" })

    expect(call_as(admin, "participant_events_update_guardian", participant_event_id: registration.id,
      guardian_participant_event_id: link.id, email: "new@example.com")).to be_error
    expect(tool_response.text).to include("another admin has to change their details")
    expect(call_as(admin, "change_requests_approve", change_request_id: request.id)).to be_error
    expect(tool_response.text).to include("another admin has to approve it")

    expect(link.guardian.reload.email).to eq("wrenna@example.com")
    expect(request.reload).to be_pending
  end

  describe "a connection limited to one of the events someone is linked to" do
    let(:user) { staff("event_admin").tap { |admin| assign(admin, "event_admin", elsewhere) } }
    let(:connection) { McpConnectionSetting.create!(application: application, resource_owner_id: user.id.to_s) }

    it "can't change a guardian another event's registration uses too" do
      guardian = create(:guardian, email: "wrenna@example.com")
      link = create(:guardian_participant_event, participant_event: registration, guardian: guardian)
      create(:guardian_participant_event, participant_event: create(:participant_event, event: elsewhere), guardian: guardian)
      change = -> {
        call_as(user, "participant_events_update_guardian", participant_event_id: registration.id,
          guardian_participant_event_id: link.id, email: "new@example.com")
      }

      connection.narrow_events!([ event.id ])
      expect(change.call).to be_error
      expect(tool_response.text).to include("an event this connection can't reach")
      expect(tool_response.text).not_to include("Undercity")
      expect(guardian.reload.email).to eq("wrenna@example.com")

      connection.update!(all_events: true)
      expect(change.call).to be_success
      expect(guardian.reload.email).to eq("new@example.com")
    end

    it "can't approve a new legal name for a participant registered at another event too" do
      create(:participant_event, event: elsewhere, participant: participant)
      request = RegistrationChangeRequest.create!(participant_event: registration, requested_by: create(:user),
        kind: :signed_identity, staff_audience: :event_admin, requested_changes: { "legal_first_name" => "Renamed" })

      connection.narrow_events!([ event.id ])
      expect(call_as(user, "change_requests_approve", change_request_id: request.id)).to be_error
      expect(participant.reload.legal_first_name).to eq("Marlow")
      expect(request.reload).to be_pending

      connection.update!(all_events: true)
      expect(call_as(user, "change_requests_approve", change_request_id: request.id)).to be_success
      expect(participant.reload.legal_first_name).to eq("Renamed")
    end
  end

  describe "a participant's date of birth, phone and home city" do
    def profile_as(user)
      expect(call_as(user, "participants_show", participant_id: participant.id)).to be_success
      json
    end

    def correct_as(user)
      call_as(user, "participants_update", participant_id: participant.id, preferred_name: "Mar", date_of_birth: "2001-01-01")
    end

    it "are hidden from, and not changed by, limited staff whatever they hold on other events" do
      limited = staff("limited").tap { |user| assign(user, "event_admin", elsewhere) }

      expect(profile_as(limited).keys).not_to include("date_of_birth", "phone", "city", "state", "country_of_residence")
      expect(correct_as(limited)).to be_success
      expect(participant.reload).to have_attributes(preferred_name: "Mar", date_of_birth: Date.new(2010, 4, 5))
    end

    it "are open to someone limited here who works with the same person at another event" do
      create(:participant_event, event: elsewhere, participant: participant)
      limited = staff("limited").tap { |user| assign(user, "ops", elsewhere) }

      expect(profile_as(limited)).to include("date_of_birth" => "2010-04-05", "phone" => "+12025550123")
    end

    it "can't be changed by joining the edit right at one event to the view at another" do
      create(:participant_event, event: elsewhere, participant: participant)
      user = staff("limited").tap { |limited| assign(limited, "safeguarding_lead", elsewhere) }

      expect(correct_as(user)).to be_success
      expect(participant.reload).to have_attributes(preferred_name: "Mar", date_of_birth: Date.new(2010, 4, 5))
    end

    it "can be changed by someone limited here whose role at another of the person's events allows it" do
      create(:participant_event, event: elsewhere, participant: participant)
      user = staff("limited").tap { |limited| assign(limited, "ops", elsewhere) }

      expect(correct_as(user)).to be_success
      expect(participant.reload.date_of_birth).to eq(Date.new(2001, 1, 1))
    end

    it "are open to the event's other roles, series members and global admins" do
      [ staff("ops"), staff("safeguarding_lead"), series_member, create(:user, global_role: "global_admin") ].each do |user|
        expect(profile_as(user)).to include("date_of_birth" => "2010-04-05", "phone" => "+12025550123", "city" => "Exampleton")
      end
      expect(correct_as(staff("ops"))).to be_success
      expect(participant.reload.date_of_birth).to eq(Date.new(2001, 1, 1))
    end
  end
end
