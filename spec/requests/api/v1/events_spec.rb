require "rails_helper"

RSpec.describe "Api::V1::Events", type: :request do
  let(:user) { User.create!(email: "events-api@example.com", name: "Staff") }
  let(:headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" } }

  def count_queries
    count = 0
    subscription = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
      count += 1 unless payload[:name].to_s.match?(/SCHEMA|TRANSACTION/)
    end
    yield
    count
  ensure
    ActiveSupport::Notifications.unsubscribe(subscription)
  end

  # The mobile app hits this on launch, and it now resolves a role and a PII
  # capability per event. Both come from plucks memoized for the whole request,
  # and the logo/banner attachments are preloaded, so the cost must stay flat.
  it "costs the same number of queries however many events the user has" do
    4.times { |i| EventRoleAssignment.create!(user: user, event: create(:event), role: i.zero? ? "limited" : "ops") }
    get api_v1_events_path, headers: headers
    expect(response).to have_http_status(:ok)
    baseline = count_queries { get api_v1_events_path, headers: headers }

    8.times { EventRoleAssignment.create!(user: user, event: create(:event), role: "ops") }
    grown = count_queries { get api_v1_events_path, headers: headers }

    expect(JSON.parse(response.body)["events"].size).to eq(12)
    expect(grown).to eq(baseline)
  end

  it "refuses an event API key with a JSON 403 instead of raising on the missing user", :raise_exceptions do
    event = create(:event)
    key = EventApiToken.generate_for(event, user: user, name: "scanner").token

    get api_v1_events_path, headers: { "Authorization" => "Bearer #{key}" }

    expect(response).to have_http_status(:forbidden)
    expect(JSON.parse(response.body)["error"]).to eq("API key is not authorized for this action")
  end

  describe "capability flags" do
    def event_payload(event)
      get api_v1_events_path, headers: headers
      JSON.parse(response.body)["events"].find { |e| e["id"] == event.id }
    end

    it "keeps read-only staff away from participants" do
      event = create(:event)
      EventRoleAssignment.create!(user: user, event: event, role: "read_only")

      expect(event_payload(event)).to include(
        "role" => "read_only",
        "can_view_participants" => false,
        "can_view_sensitive_data" => false
      )
    end

    it "lets limited staff see participants without PII or sensitive data" do
      event = create(:event)
      EventRoleAssignment.create!(user: user, event: event, role: "limited")

      expect(event_payload(event)).to include(
        "can_view_participants" => true,
        "can_view_participant_pii" => false,
        "can_view_sensitive_data" => false
      )
    end

    it "gives safeguarding leads sensitive data" do
      event = create(:event)
      EventRoleAssignment.create!(user: user, event: event, role: "safeguarding_lead")

      expect(event_payload(event)).to include(
        "can_view_participants" => true,
        "can_view_sensitive_data" => true
      )
    end

    it "opens the incident log to any role on the event" do
      event = create(:event)
      EventRoleAssignment.create!(user: user, event: event, role: "read_only")

      expect(event_payload(event)["can_view_incidents"]).to be(true)
    end

    it "reports whether the event runs travel" do
      with_travel = create(:event)
      without_travel = create(:event)
      without_travel.update!(travel_enabled: false)
      [ with_travel, without_travel ].each do |event|
        EventRoleAssignment.create!(user: user, event: event, role: "ops")
      end

      expect(event_payload(with_travel)["travel_enabled"]).to be(true)
      expect(event_payload(without_travel)["travel_enabled"]).to be(false)
    end

    it "reports whether the event uses groups and freedom waivers" do
      with_both = create(:event, groups_enabled: true, freedom_waivers_enabled: true)
      with_neither = create(:event, groups_enabled: false, freedom_waivers_enabled: false)
      [ with_both, with_neither ].each do |event|
        EventRoleAssignment.create!(user: user, event: event, role: "read_only")
      end

      expect(event_payload(with_both)).to include("groups_enabled" => true, "freedom_waivers_enabled" => true)
      expect(event_payload(with_neither)).to include("groups_enabled" => false, "freedom_waivers_enabled" => false)
    end

    describe "check-in readers" do
      def reader_flags(event)
        event_payload(event).slice("can_manage_readers", "can_show_freedom_waiver_on_readers")
      end

      it "lets read-only staff look and nothing more" do
        event = create(:event)
        EventRoleAssignment.create!(user: user, event: event, role: "read_only")

        expect(reader_flags(event)).to eq("can_manage_readers" => false, "can_show_freedom_waiver_on_readers" => false)
        expect(user.can_change_event?(event)).to be(false)
      end

      %w[event_admin ops limited].each do |role|
        it "lets #{role} staff manage readers, but not show freedom waivers on them" do
          event = create(:event)
          EventRoleAssignment.create!(user: user, event: event, role: role)

          expect(reader_flags(event)).to eq("can_manage_readers" => true, "can_show_freedom_waiver_on_readers" => false)
          expect(user.can_change_event?(event)).to be(true)
          expect(Reader.may_show_freedom_waiver?(user, event)).to be(false)
        end
      end

      it "lets a safeguarding lead show freedom waivers on a reader" do
        event = create(:event)
        EventRoleAssignment.create!(user: user, event: event, role: "safeguarding_lead")

        expect(reader_flags(event)).to eq("can_manage_readers" => true, "can_show_freedom_waiver_on_readers" => true)
        expect(Reader.may_show_freedom_waiver?(user, event)).to be(true)
      end

      it "lets a series member manage readers, as an event admin would" do
        series = create(:event_series)
        event = create(:event, event_series: series)
        EventRoleAssignment.create!(user: user, event: event, role: "read_only")
        SeriesRoleAssignment.create!(user: user, event_series: series, role: "organizer")

        expect(reader_flags(event)).to eq("can_manage_readers" => true, "can_show_freedom_waiver_on_readers" => false)
        expect(user.can_change_event?(event)).to be(true)
        expect(Reader.may_show_freedom_waiver?(user, event)).to be(false)
      end

      it "gives a global admin both, and global read-only staff neither" do
        event = create(:event)

        user.update!(global_role: "global_admin")
        expect(reader_flags(event)).to eq("can_manage_readers" => true, "can_show_freedom_waiver_on_readers" => true)

        user.update!(global_role: "read_only")
        expect(reader_flags(event)).to eq("can_manage_readers" => false, "can_show_freedom_waiver_on_readers" => false)
        expect(user.can_change_event?(event)).to be(false)
      end
    end
  end
end
