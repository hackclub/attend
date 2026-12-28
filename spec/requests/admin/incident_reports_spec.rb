require "rails_helper"

RSpec.describe "Admin::IncidentReports (HQ inbox)", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, name: "Example Camp") }
  let(:other_event) { create(:event, name: "Other Camp") }
  let(:global_admin) { create(:user, email: "ga-inbox@example.com", global_role: "global_admin", incident_reports_access: true) }
  let(:event_admin) do
    create(:user, email: "ea-inbox@example.com").tap { |u| EventRoleAssignment.create!(user: u, event: event, role: "event_admin") }
  end

  let!(:public_report) { create(:incident_report, event: event, summary: "Filed from the public form") }
  let!(:log_entry) { create(:incident, event: event, reported_by: event_admin, summary: "Only in the event log", visible_to_roles: %w[ops]) }
  let!(:escalated) do
    create(:incident, event: other_event, reported_by: event_admin, summary: "Escalated entry").tap do |incident|
      create(:incident_report, event: other_event, incident: incident, user: event_admin, summary: "HQ copy of escalated entry", status: "in_review")
    end
  end

  it "shows reports to HQ and every event's incident log to a global admin" do
    sign_in global_admin
    get admin_incident_reports_path

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Filed from the public form", "Only in the event log", "Escalated entry")
    expect(response.body).to include("Event incident log", "Public form")
    expect(response.body).to include(admin_event_incident_path(other_event, escalated))
    expect(response.body).to include("High priority · ≈ 5 minutes", "/docs/organizers/reporting-incidents")
  end

  it "filters the log section by event and hides closed entries until resolved ones are shown" do
    sign_in global_admin
    log_entry.update!(status: "closed")

    get admin_incident_reports_path(view: "logs", event_id: event.id, resolved: "1")
    expect(response.body).to include("Only in the event log")
    expect(response.body).not_to include("Filed from the public form")

    get admin_incident_reports_path(view: "logs", event_id: event.id)
    expect(response.body).not_to include("Only in the event log")
  end

  it "hides resolved HQ reports until the toggle is on" do
    sign_in global_admin
    public_report.update!(status: "resolved")

    get admin_incident_reports_path(view: "reports")
    expect(response.body).not_to include("Filed from the public form")
    expect(response.body).to include("HQ copy of escalated entry", "(1 hidden)")

    get admin_incident_reports_path(view: "reports", resolved: "1")
    expect(response.body).to include("Filed from the public form")
  end

  it "links a report filed from an incident log back to its incident" do
    sign_in global_admin
    get admin_incident_report_path(escalated.hq_report)
    expect(response.body).to include(admin_event_incident_path(other_event, escalated))
  end

  it "turns away event admins" do
    sign_in event_admin
    get admin_incident_reports_path
    expect(response).to have_http_status(:redirect)
    expect(response.body).not_to include("Filed from the public form")
  end

  describe "escalating to the fire department" do
    include ActiveJob::TestHelper

    it "offers the action to HQ staff on a report the channel doesn't have" do
      sign_in global_admin
      get admin_incident_report_path(public_report)
      expect(response.body).to include("Escalate to fire department", admin_escalate_incident_report_to_fire_department_path(public_report))
    end

    it "records who sent it, notes it on the timeline and posts it once" do
      sign_in global_admin
      get admin_incident_report_path(public_report) # warm-up so the audit row attaches to the report

      expect {
        post admin_escalate_incident_report_to_fire_department_path(public_report)
      }.to have_enqueued_job(SendIncidentReportToFireDepartmentJob).with(public_report.id).exactly(:once)

      expect(response).to redirect_to(admin_incident_report_path(public_report))
      expect(public_report.reload).to have_attributes(fire_department_escalated_by: global_admin)
      expect(public_report.fire_department_escalated_at).to be_present
      expect(public_report.comments.last).to have_attributes(source: "fire_department", user: global_admin)
      expect(AuditLog.where(action: "escalate_to_fire_department", record: public_report, actor: global_admin)).to exist

      expect {
        post admin_escalate_incident_report_to_fire_department_path(public_report)
      }.not_to have_enqueued_job(SendIncidentReportToFireDepartmentJob)
      expect(flash[:notice]).to eq("The fire department already has this report.")

      follow_redirect!
      expect(response.body).to include("Escalated to the fire department")
      expect(response.body).not_to include("Escalate to fire department")
    end

    it "works for any report type, medical included" do
      public_report.update!(incident_type: "medical_emergency")
      sign_in global_admin

      expect {
        post admin_escalate_incident_report_to_fire_department_path(public_report)
      }.to have_enqueued_job(SendIncidentReportToFireDepartmentJob)
    end

    it "counts a report whose log entry an organizer already posted to Firehouse" do
      escalated.update_columns(slack_message_ts: "1700000000.000100")
      sign_in global_admin

      expect {
        post admin_escalate_incident_report_to_fire_department_path(escalated.hq_report)
      }.not_to have_enqueued_job(SendIncidentReportToFireDepartmentJob)
    end

    it "is refused to organizers" do
      sign_in event_admin

      expect {
        post admin_escalate_incident_report_to_fire_department_path(public_report)
      }.not_to have_enqueued_job(SendIncidentReportToFireDepartmentJob)
      expect(public_report.reload.fire_department_escalated_at).to be_nil
    end
  end

  context "with the admin console beta" do
    it "renders the same inbox" do
      sign_in global_admin
      get admin_incident_reports_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Incidents", "Only in the event log", "Event incident log")
    end
  end
end
