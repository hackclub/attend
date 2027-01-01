require "rails_helper"

RSpec.describe "Readers in the admin", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, name: "Campfire Flagship", starts_at: 1.day.ago, ends_at: 1.day.from_now) }
  let(:admin) { create(:user, name: "Ada Admin", global_role: "global_admin") }
  let(:ops) { create(:user, name: "Opal Ops").tap { |user| create(:event_role_assignment, user: user, event: event, role: "ops") } }
  let!(:reader) { create(:reader, event: event, name: "Door 1", operator: admin, serial: "pm3-0a1b2c") }

  before { sign_in admin }

  describe "the Readers page" do
    it "lists each reader with its scan point and what it last reported" do
      reader.record_heartbeat!(firmware_version: "1.2.0", queued_scans: 3, nfc: "ready")
      create(:reader, event: event, name: "Gone").revoke!(by: admin)
      create(:reader, name: "Another Event's")

      get admin_event_readers_path(event)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Door 1", "pm3-0a1b2c", reader.scan_context.name, "Online", "1.2.0", "Pair a reader")
      expect(response.body).to include("It last reported 3 scans waiting to be sent")
      expect(response.body).not_to include("Gone", "Another Event")
    end

    it "shows a reader that stopped reporting as offline, and one that never has as waiting" do
      reader.record_heartbeat!
      create(:reader, event: event, name: "Door 2")
      travel 5.minutes

      get admin_event_readers_path(event)

      expect(response.body).to include("Offline", "Not reported in yet")
    end

    it "flags a reader whose operator lost access, with a way to take it over" do
      reader.update!(operator: ops)
      EventRoleAssignment.where(user: ops).destroy_all

      get admin_event_readers_path(event)
      expect(response.body).to include("Door 1 has stopped scanning", "Suspended", "Take over")

      post take_over_admin_event_reader_path(event, reader)
      expect(reader.reload).to have_attributes(operator: admin, suspended?: false)
      expect(AuditLog.find_by!(action: "take_over", record: reader).actor).to eq(admin)
    end

    it "says so when nothing is paired" do
      reader.revoke!(by: admin)

      get admin_event_readers_path(event)

      expect(response.body).to include("No readers paired")
    end

    it "is linked from the check-ins page" do
      get admin_event_scans_path(event)

      expect(response.body).to include(admin_event_readers_path(event))
    end
  end

  describe "editing a reader" do
    it "shows its settings, and warns before moving one that reports queued scans" do
      create(:event, name: "Other Event", starts_at: 1.day.from_now, ends_at: 2.days.from_now)
      reader.update_by(admin, settings: { brightness: 6000 })
      reader.record_heartbeat!(queued_scans: 2)

      get edit_admin_event_reader_path(event, reader)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(
        "Edit reader", 'value="6000"', "Move to another event", "Other Event",
        "This reader is holding scans it hasn", "It last reported 2 scans waiting to be sent"
      )
    end

    it "renames it, changes its scan point and its settings" do
      lunch = event.scan_contexts.create!(name: "Lunch", kind: "tracking_only")
      reader.update_by(admin, settings: { beep: true })

      patch admin_event_reader_path(event, reader), params: { reader: {
        name: "Lunch line", scan_context_id: lunch.id,
        settings: { show_group: "0", result_seconds: "4", brightness: "", beep: "", offline: "reject" }
      } }

      expect(response).to redirect_to(admin_event_readers_path(event))
      expect(reader.reload).to have_attributes(
        name: "Lunch line", scan_context: lunch,
        settings: { "show_group" => false, "result_seconds" => 4.0, "offline" => "reject" }
      )
      expect(AuditLog.find_by!(action: "update", record: reader).actor).to eq(admin)
    end

    it "shows the form again for a value a reader couldn't use" do
      patch admin_event_reader_path(event, reader), params: { reader: { name: "Door 1", settings: { brightness: "20000" } } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.body).to include("Brightness must be a whole number from 0 to 10000")
      expect(reader.reload.settings).to eq({})
    end

    it "keeps the freedom waiver switch for safeguarding leads and global admins" do
      event.update!(freedom_waivers_enabled: true)
      sign_in ops

      get edit_admin_event_reader_path(event, reader)
      expect(response.body).to include("Only a safeguarding lead or a global admin can switch this on.")

      patch admin_event_reader_path(event, reader), params: { reader: { name: "Door 1", settings: { show_freedom_waiver: "1" } } }
      expect(response).to have_http_status(:unprocessable_content)
      expect(reader.reload.settings).to eq({})

      sign_in admin
      patch admin_event_reader_path(event, reader), params: { reader: { name: "Door 1", settings: { show_freedom_waiver: "1" } } }
      expect(reader.reload.settings).to eq("show_freedom_waiver" => true)
    end

    it "moves it to another event the person can change" do
      destination = create(:event, name: "Other Event")

      post move_admin_event_reader_path(event, reader), params: { event_id: destination.id }

      expect(response).to redirect_to(admin_event_readers_path(event))
      expect(reader.reload).to have_attributes(event: destination, operator: admin)
    end

    it "won't move it to an event the person can't change" do
      destination = create(:event)
      sign_in ops

      post move_admin_event_reader_path(event, reader), params: { event_id: destination.id }

      expect(response).not_to be_successful
      expect(reader.reload.event).to eq(event)
    end
  end

  describe "unpairing" do
    it "revokes the reader's token at once and keeps its scans named" do
      token = reader.issue_token!

      delete admin_event_reader_path(event, reader)

      expect(response).to redirect_to(admin_event_readers_path(event))
      expect(reader.reload).to have_attributes(revoked?: true, revoked_by: admin)
      expect(Reader.find_by_token(token)).to be_nil
      expect(AuditLog.find_by!(action: "destroy", record: reader).actor).to eq(admin)
    end
  end

  it "is read-only for read-only staff" do
    read_only = create(:user)
    create(:event_role_assignment, user: read_only, event: event, role: "read_only")
    create(:event_role_assignment, user: read_only, event: create(:event), role: "ops")
    sign_in read_only

    patch admin_event_reader_path(event, reader), params: { reader: { name: "Hijacked" } }
    delete admin_event_reader_path(event, reader)

    expect(reader.reload).to have_attributes(name: "Door 1", revoked?: false)
  end
end
