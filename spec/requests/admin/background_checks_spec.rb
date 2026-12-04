require "rails_helper"

RSpec.describe "Admin background checks", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:admin) { create(:user, global_role: "global_admin") }
  let(:event) { create(:event) }
  let(:organizer) { create(:event_role_assignment, event: event, role: "event_admin").user }

  it "is closed to everyone but global admins" do
    check = create(:background_check, user: organizer, note: "Example note")
    sign_in organizer

    get admin_person_background_checks_path(organizer)
    expect(response).to redirect_to(admin_root_path)
    get new_admin_person_background_check_path(organizer)
    expect(response).to redirect_to(admin_root_path)
    expect { post admin_person_background_checks_path(organizer), params: { background_check: { status: "clear" } } }
      .not_to change(BackgroundCheck, :count)
    patch admin_person_background_check_path(organizer, check), params: { background_check: { status: "canceled" } }
    expect(check.reload.status).to eq("clear")
  end

  it "never shows an event admin a check on the staff page" do
    create(:background_check, user: organizer)
    sign_in organizer
    get select_admin_event_path(slug: event.slug)

    get admin_event_staff_index_path(event_slug: event.slug)
    expect(response.body).not_to include("background-checks", "None on file")
  end

  context "as a global admin" do
    before { sign_in admin }

    it "records a check, encrypts its note and keeps it out of the history" do
      get new_admin_person_background_check_path(organizer)
      expect(response).to have_http_status(:ok)

      post admin_person_background_checks_path(organizer), params: { background_check: {
        provider: "checkr", package: "Example package", status: "clear", completed_on: "2026-11-01", expires_on: "2028-11-01",
        external_reference: "https://example.com/reports/example", note: "Example note"
      } }
      expect(response).to redirect_to(admin_person_background_checks_path(organizer))

      check = organizer.background_checks.sole
      expect(check).to have_attributes(status: "clear", recorded_by: admin, package: "Example package", note: "Example note")
      expect(BackgroundCheck.connection.select_value("SELECT note FROM background_checks")).not_to include("Example note")
      expect(PaperTrail::Version.where(item_type: "BackgroundCheck").pluck(:object_changes).join).not_to include("Example note")
      audit = AuditLog.where(record_type: "BackgroundCheck").last
      expect(audit.to_json).not_to include("Example note")

      expect { get admin_person_background_checks_path(organizer) }.to have_enqueued_job(AuditViewJob)
        .with(hash_including(record_type: "User", record_id: organizer.id, metadata: { "what" => "background_checks" }))
      expect(response.body).to include("Clear", "Example package", "Open report", "Example note")
    end

    it "needs a completion date once a check is back, and an expiry after it" do
      post admin_person_background_checks_path(organizer), params: { background_check: { status: "consider" } }
      expect(response).to have_http_status(:unprocessable_entity)

      post admin_person_background_checks_path(organizer), params: { background_check: { status: "clear", completed_on: "2026-11-01", expires_on: "2026-10-01" } }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(BackgroundCheck.count).to eq(0)

      post admin_person_background_checks_path(organizer), params: { background_check: { status: "in_progress" } }
      expect(BackgroundCheck.count).to eq(1)
    end

    it "updates a check when the result comes back" do
      check = create(:background_check, user: organizer, status: "in_progress", completed_on: nil, expires_on: nil)

      patch admin_person_background_check_path(organizer, check), params: { background_check: { status: "consider", completed_on: "2026-11-20" } }
      expect(check.reload).to have_attributes(status: "consider", completed_on: Date.new(2026, 11, 20))
    end

    it "shows the latest check in the directory and on the event staff page, and finds who needs one" do
      create(:background_check, user: organizer, completed_on: Date.current - 800, expires_on: Date.current - 70)
      volunteer = create(:event_volunteer, event: event).user

      get admin_people_path
      expect(response.body).to include("Expired", "None on file")

      get admin_people_path(check: "none")
      expect(response.body).to include(volunteer.email)
      expect(response.body).not_to include(organizer.email)

      get admin_people_path(check: "expiring")
      expect(response.body).to include(organizer.email)
      expect(response.body).not_to include(volunteer.email)

      get select_admin_event_path(slug: event.slug)
      get admin_event_staff_index_path(event_slug: event.slug)
      expect(response.body).to include("Expired", admin_person_background_checks_path(organizer))
    end

    it "leaves eligibility alone whatever a check says" do
      create(:background_check, user: organizer, status: "consider")
      expect(organizer.eligible_to_work_events?).to be(true)
    end
  end

  describe BackgroundCheck do
    it "tells a check that's running out from one that has" do
      expect(build(:background_check).state).to eq("clear")
      expect(build(:background_check, expires_on: Date.current + 10).state).to eq("expiring")
      expect(build(:background_check, expires_on: Date.current - 1).state).to eq("expired")
      expect(build(:background_check, status: "in_progress").state).to eq("in_progress")
    end
  end
end
