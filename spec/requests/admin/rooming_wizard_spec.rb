require "rails_helper"

RSpec.describe "Admin::RoomingWizard", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:admin) { User.create!(email: "admin-rooming@example.com", name: "Admin", global_role: "global_admin") }
  let(:event) { create(:event) }
  let!(:rooming_plan) do
    event.main_rooming_context.create_rooming_plan!(event: event, created_by_user: admin, room_capacity: 2, status: :draft)
  end

  before { sign_in admin }

  describe "GET preferences" do
    context "with the admin console beta" do
      it "offers sentence-case manual assignment without auto-assigning" do
        get preferences_admin_event_rooming_wizard_path(event.slug)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Assign manually")
        expect(response.body).to include(manual_assign_admin_event_rooming_wizard_path(event.slug))
      end
    end
  end

  describe "the group tabs" do
    let!(:group) { create(:group, event: event) }

    before { event.update!(groups_enabled: true) }

    def tab_links
      Nokogiri::HTML(response.body).css("[aria-labelledby=rooming-group-filter-label] a").map { |a| a["href"] }
    end

    it "link to this page whatever the address carries" do
      get setup_admin_event_rooming_wizard_path(event.slug), params: { script_name: "//elsewhere.example.com", group_id: group.id }

      setup_path = setup_admin_event_rooming_wizard_path(event.slug)
      expect(tab_links).to eq([ setup_path, "#{setup_path}?group_id=#{group.id}" ])
    end

    it "keep the stay being worked on" do
      stay = event.rooming_contexts.create!(name: "Night after", kind: "post_event")

      get setup_admin_event_rooming_wizard_path(event.slug, stay_id: stay.id)

      expect(tab_links).to all(include(stay.id))
    end
  end

  describe "POST manual_assign" do
    it "continues to assignments without changing existing assignments" do
      participant_event = create(:participant_event, event: event)
      room = event.main_rooming_context.rooms.create!(capacity: 2)
      assignment = RoomAssignment.create!(room: room, participant_event: participant_event)

      expect do
        post manual_assign_admin_event_rooming_wizard_path(event.slug)
      end.not_to change(RoomAssignment, :count)

      expect(response).to redirect_to(assignments_admin_event_rooming_wizard_path(event.slug))
      expect(rooming_plan.reload).to be_preferences_linked
      expect(assignment.reload.room).to eq(room)
    end

    it "makes assignments the latest wizard step" do
      post manual_assign_admin_event_rooming_wizard_path(event.slug)

      get admin_event_rooming_wizard_path(event.slug)

      expect(response).to redirect_to(assignments_admin_event_rooming_wizard_path(event.slug))
    end
  end

  # A `replace` swaps out the target element itself, so the streamed template's
  # root must carry the target's id or every later stream at that id no-ops.
  # An `update` keeps the target and only swaps its contents.
  describe "assignments board turbo streams" do
    let(:turbo_headers) { { "Accept" => "text/vnd.turbo-stream.html" } }
    let!(:room) { event.main_rooming_context.rooms.create!(capacity: 2) }
    let!(:participant_event) do
      create(:participant_event, event: event).tap(&:create_accommodation!)
    end

    def streams
      Nokogiri::HTML5.fragment(response.body).css("turbo-stream")
    end

    def expect_targets_survive(*targets)
      expect(streams.map { |s| s["target"] }).to include(*targets)

      streams.each do |stream|
        next unless stream["action"] == "replace"

        roots = stream.at_css("template").children.select(&:element?)
        expect(roots.map { |el| el["id"] }).to eq([ stream["target"] ]),
          "replace of ##{stream["target"]} would drop the target id"
      end
    end

    def rooms_container_stream
      streams.find { |s| s["target"] == "rooms_container" }
    end

    # The original and console assignments boards both wrap the room list in
    # #rooms_container > #rooms_list, so the streams must hold for either UI.
    { "with the admin console beta" => true }.each do |ui, console|
      context ui do
        it "keeps #rooms_container after a participant is moved into a room" do
          post move_assignment_admin_event_rooming_wizard_path(event.slug),
            params: { participant_event_id: participant_event.id, room_id: room.id },
            headers: turbo_headers

          expect(response).to have_http_status(:ok)
          expect(rooms_container_stream["action"]).to eq("update")
          expect(rooms_container_stream.at_css("template #rooms_list #room_#{room.id}[data-room-id='#{room.id}']")).to be_present
          expect_targets_survive("summary_bar", "unassigned_sidebar", "rooms_container")
        end

        it "keeps #rooms_container after toggling an exemption" do
          post toggle_exempt_admin_event_rooming_wizard_path(event.slug),
            params: { participant_event_id: participant_event.id },
            headers: turbo_headers

          expect(response).to have_http_status(:ok)
          expect(rooms_container_stream["action"]).to eq("update")
          expect_targets_survive("summary_bar", "unassigned_sidebar", "rooms_container")
        end

        it "keeps the room card id when a room is updated" do
          patch update_room_admin_event_rooming_wizard_path(event.slug),
            params: { room_id: room.id, name: "Room Narwhal" },
            headers: turbo_headers

          expect(response).to have_http_status(:ok)
          expect_targets_survive("summary_bar", "room_#{room.id}")
        end

        it "keeps the room card id when staff are added" do
          post add_staff_admin_event_rooming_wizard_path(event.slug),
            params: { room_id: room.id, staff_name: "Captain Placeholder" },
            headers: turbo_headers

          expect(response).to have_http_status(:ok)
          expect_targets_survive("summary_bar", "room_#{room.id}")
        end

        it "renders #rooms_container exactly once on the initial page" do
          get assignments_admin_event_rooming_wizard_path(event.slug)

          page = Nokogiri::HTML5(response.body)
          expect(page.css("#rooms_container").size).to eq(1)
          expect(page.css("#rooms_container > #rooms_list").size).to eq(1)
        end
      end
    end
  end

  describe "POST link_preference" do
    { "with the admin console beta" => true }.each do |ui, console|
      context ui do
        it "updates the preference links wrapper instead of replacing it" do
          participant_event = create(:participant_event, event: event).tap(&:create_accommodation!)
          target = create(:participant_event, event: event).tap(&:create_accommodation!)

          post link_preference_admin_event_rooming_wizard_path(event.slug),
            params: { participant_event_id: participant_event.id, target_participant_event_id: target.id, kind: "preference", rank: 1 },
            headers: { "Accept" => "text/vnd.turbo-stream.html" }

          stream = Nokogiri::HTML5.fragment(response.body).at_css("turbo-stream[target='preference_links_#{participant_event.id}']")
          expect(stream["action"]).to eq("update")
        end
      end
    end
  end

  # A post-event stay sits alongside the main stay. Until the wizard has a
  # stay switcher it's reached with /stays/:stay_id, and nothing done in one stay
  # may touch the other's rooms.
  describe "with a post-event stay" do
    let(:post_event) { event.rooming_contexts.create!(name: "Post-event night", kind: :post_event, enrollment: :everyone) }
    let!(:participant_event) do
      create(:participant_event, event: event, status: "complete").tap { |pe| pe.create_accommodation!(gender_identity: "female") }
    end
    let!(:main_room) { event.main_rooming_context.rooms.create!(capacity: 2) }
    let!(:post_room) { post_event.rooms.create!(capacity: 2) }

    it "moves someone into a post-event room without taking their main-stay room" do
      main_assignment = RoomAssignment.create!(room: main_room, participant_event: participant_event)

      post move_assignment_admin_event_rooming_wizard_path(event.slug, stay_id: post_event.id),
        params: { participant_event_id: participant_event.id, room_id: post_room.id },
        headers: { "Accept" => "text/vnd.turbo-stream.html" }

      expect(response).to have_http_status(:ok)
      expect(main_assignment.reload.room).to eq(main_room)
      expect(participant_event.room_assignments.find_by(rooming_context: post_event).room).to eq(post_room)
    end

    { "with the admin console beta" => true }.each do |ui, console|
      it "keeps the wizard's own links inside the stay #{ui}" do
        get assignments_admin_event_rooming_wizard_path(event.slug, stay_id: post_event.id)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(move_assignment_admin_event_rooming_wizard_path(event.slug, stay_id: post_event.id))
        # Spelled out: after the request above, the path helper recalls
        # stay_id and would hand back the stay's own URL.
        expect(response.body).not_to include(%("/admin/events/#{event.slug}/rooming_wizard/move_assignment"))

        urls = Nokogiri::HTML5(response.body).at_css("[data-controller~='rooming-assignments']")
          .attribute_nodes.select { |a| a.name.end_with?("-url-value") }.map(&:value)
        expect(urls.size).to eq(6)
        expect(urls).to all(start_with("/admin/events/#{event.slug}/stays/#{post_event.id}/rooming_wizard/"))
      end
    end

    it "won't put someone in another stay's room" do
      post move_assignment_admin_event_rooming_wizard_path(event.slug),
        params: { participant_event_id: participant_event.id, room_id: post_room.id },
        headers: { "Accept" => "text/vnd.turbo-stream.html" }

      # Not-found is handled app-wide with a redirect.
      expect(response).to have_http_status(:redirect)
      expect(RoomAssignment.count).to eq(0)
    end

    it "auto-assigns the main stay without clearing post-event assignments" do
      post_assignment = RoomAssignment.create!(room: post_room, participant_event: participant_event)

      post auto_assign_admin_event_rooming_wizard_path(event.slug)

      expect(post_assignment.reload.room).to eq(post_room)
      expect(participant_event.reload.room_assignment.rooming_context).to be_main
      expect(post_event.rooms.reload).to contain_exactly(post_room)
    end

    it "exports only the requested stay's rooms" do
      main_room.update!(name: "Main 101")
      post_room.update!(name: "Post 201")
      RoomAssignment.create!(room: post_room, participant_event: participant_event)

      get export_csv_admin_event_rooming_wizard_path(event.slug, stay_id: post_event.id, format: :csv)

      expect(response.body).to include("Post 201")
      expect(response.body).not_to include("Main 101")
    end

    it "exports a name that looks like a formula as text" do
      participant_event.participant.update!(legal_first_name: "=1+1")
      RoomAssignment.create!(room: post_room, participant_event: participant_event)

      get export_csv_admin_event_rooming_wizard_path(event.slug, stay_id: post_event.id, format: :csv)

      expect(CSV.parse(response.body).last[1]).to eq("'=1+1")
    end
  end

  describe "GET finalize" do
    let(:stay) { event.main_rooming_context }
    let(:room) { stay.rooms.create!(capacity: 3) }

    # Each roomed person is a token; someone who has arrived gets a success
    # status inside theirs.
    def arrived?(first_name)
      token = Nokogiri::HTML(response.body).css("span.cs-token").find { |t| t.text.strip.start_with?(first_name) }
      raise KeyError, first_name unless token
      token.at_css(".cs-status-success").present?
    end

    def roomed(first_name)
      create(:participant_event, event: event, participant: create(:participant, legal_first_name: first_name)).tap do |pe|
        RoomAssignment.create!(room: room, participant_event: pe)
      end
    end

    it "shows people scanned at the stay's own check-in point as arrived" do
      other_hotel = event.scan_contexts.create!(name: "Other hotel", kind: "lodging")
      arrived = roomed("Arrived")
      elsewhere = roomed("Elsewhere")
      Scan.create!(participant_event: arrived, scan_context: stay.scan_context, user: admin, scanned_at: Time.current)
      Scan.create!(participant_event: elsewhere, scan_context: other_hotel, user: admin, scanned_at: Time.current)

      get finalize_admin_event_rooming_wizard_path(event.slug)

      expect(response).to have_http_status(:ok)
      expect(arrived?("Arrived")).to be(true)
      expect(arrived?("Elsewhere")).to be(false)
    end

    it "falls back to any Lodging point for a stay without its own" do
      stay.scan_context.destroy!
      lodging = event.scan_contexts.create!(name: "Hotel lobby", kind: "lodging")
      lunch = event.scan_contexts.create!(name: "Lunch", kind: "tracking_only")
      arrived = roomed("Arrived")
      lunching = roomed("Lunching")
      Scan.create!(participant_event: arrived, scan_context: lodging, user: admin, scanned_at: Time.current)
      Scan.create!(participant_event: lunching, scan_context: lunch, user: admin, scanned_at: Time.current)

      get finalize_admin_event_rooming_wizard_path(event.slug)

      expect(response).to have_http_status(:ok)
      expect(arrived?("Arrived")).to be(true)
      expect(arrived?("Lunching")).to be(false)
    end
  end

  describe "hardening" do
    let(:stay) { event.main_rooming_context }

    def camper
      create(:participant_event, event: event, status: "complete").tap { |pe| pe.create_accommodation!(gender_identity: "female") }
    end

    it "won't delete another event's roommate links" do
      other_event = create(:event)
      mine = create(:participant_event, event: other_event)
      theirs = create(:participant_event, event: other_event)
      link = RoommatePreference.create!(participant_event: mine, preferred_participant_event: theirs, rank: 1)

      delete unlink_preference_admin_event_rooming_wizard_path(event.slug), params: { link_id: link.id, kind: "preference" }

      # The admin turns a missing record into a redirect back with an alert.
      expect(response).not_to have_http_status(:ok)
      expect(RoommatePreference.exists?(link.id)).to be(true)
    end

    it "refuses a roommate link from someone to themselves" do
      person = camper

      post link_preference_admin_event_rooming_wizard_path(event.slug),
        params: { participant_event_id: person.id, target_participant_event_id: person.id, kind: "preference" }

      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "keeps someone's room when the room they're dragged to is full" do
      current = stay.rooms.create!(name: "A", capacity: 2)
      full = stay.rooms.create!(name: "B", capacity: 1)
      mover = camper
      RoomAssignment.create!(room: current, participant_event: mover)
      RoomAssignment.create!(room: full, participant_event: camper)

      post move_assignment_admin_event_rooming_wizard_path(event.slug),
        params: { participant_event_id: mover.id, room_id: full.id }, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to eq("B is full.")
      expect(RoomAssignment.find_by(participant_event: mover).room).to eq(current)
    end

    it "won't add staff past a room's capacity" do
      room = stay.rooms.create!(capacity: 2, staff_names: "Staff One, Staff Two")

      post add_staff_admin_event_rooming_wizard_path(event.slug), params: { room_id: room.id, staff_name: "Staff Three" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(room.reload.staff_count).to eq(2)
    end

    it "won't shrink a room below the people in it" do
      room = stay.rooms.create!(capacity: 2)
      2.times { RoomAssignment.create!(room: room, participant_event: camper) }

      patch update_room_admin_event_rooming_wizard_path(event.slug), params: { room_id: room.id, capacity: 1 }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(room.reload.capacity).to eq(2)
    end

    it "won't redo room setup while rooming is locked" do
      room = stay.rooms.create!(capacity: 2)
      rooming_plan.update!(locked: true)

      post setup_admin_event_rooming_wizard_path(event.slug), params: { room_configurations: [ { capacity: 3, count: 1 } ] }

      expect(Room.exists?(room.id)).to be(true)
      expect(stay.rooms.count).to eq(1)
    end
  end
end
