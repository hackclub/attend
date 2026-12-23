require "rails_helper"

RSpec.describe "Admin::Incidents", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:event) { create(:event, starts_at: 1.day.ago, ends_at: 1.day.from_now) }
  let(:event_admin) do
    create(:user, name: "Event Admin", email: "ea-incidents@example.com").tap do |user|
      EventRoleAssignment.create!(user: user, event: event, role: "event_admin")
    end
  end
  let(:ops) do
    create(:user, name: "Ops Person", email: "ops-incidents@example.com").tap do |user|
      EventRoleAssignment.create!(user: user, event: event, role: "ops")
    end
  end

  let(:incident_params) do
    { category: "behavior", severity: "s2", status: "open", summary: "Shoving in the queue",
      details: "Two attendees shoved each other.", visible_to_roles: [ "event_admin" ] }
  end
  let(:hq_report_params) { { reporter_phone: "+14155550177", emergency_services_called: "0" } }
  let(:participant_event) { create(:participant_event, event: event) }
  let(:medical_params) do
    incident_params.merge(category: "medical", participant_event_ids: [ participant_event.id ], helping_staff_ids: [ ops.id ])
  end

  before do
    sign_in event_admin
    get admin_event_incidents_path(event) # warm-up so audit rows attach to the right record
  end

  describe "POST create" do
    it "logs an S2 incident without involving HQ" do
      expect {
        post admin_event_incidents_path(event), params: { incident: incident_params }
      }.to change(Incident, :count).by(1).and not_change(IncidentReport, :count)

      expect(response).to redirect_to(admin_event_incident_path(event, Incident.last))
      expect(Incident.last.reported_by).to eq(event_admin)
    end

    it "ignores an old client's escalate flag below S1" do
      expect {
        post admin_event_incidents_path(event), params: { incident: incident_params, escalate: "1", escalation: hq_report_params }
      }.to change(Incident, :count).by(1).and not_change(IncidentReport, :count)
    end

    %w[s0 s1].each do |level|
      it "files an #{level.upcase} incident with HQ on save, without posting to the fire department" do
        expect {
          post admin_event_incidents_path(event), params: { incident: incident_params.merge(severity: level), hq_report: hq_report_params }
        }.to change(Incident, :count).by(1).and change(IncidentReport, :count).by(1)
          .and have_enqueued_job(SendIncidentReportToSlackJob)
          .and not_have_enqueued_job(SendIncidentToSlackJob)

        incident = Incident.last
        expect(incident.hq_report).to have_attributes(priority: level, reporter_phone: "+14155550177", user: event_admin)
        follow_redirect!
        expect(response.body).to include("Filed with Hack Club HQ")
      end
    end

    it "takes the callback number from an old client's escalation params" do
      post admin_event_incidents_path(event), params: { incident: incident_params.merge(severity: "s1"), escalation: hq_report_params }
      expect(Incident.last.hq_report.reporter_phone).to eq("+14155550177")
    end

    it "files medical S0 incidents too, paging HQ" do
      expect {
        post admin_event_incidents_path(event), params: { incident: medical_params.merge(severity: "s0"), hq_report: hq_report_params }
      }.to have_enqueued_job(InitiateEmergencyIncidentCallsJob).and not_have_enqueued_job(SendIncidentToSlackJob)
    end

    it "refuses to create an S0/S1 entry whose HQ report would be invalid" do
      expect {
        post admin_event_incidents_path(event), params: { incident: incident_params.merge(severity: "s1"), hq_report: hq_report_params.merge(reporter_phone: "") }
      }.to not_change(Incident, :count).and not_change(IncidentReport, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("HQ report:")
    end

    it "strips the form's blank role placeholder" do
      post admin_event_incidents_path(event), params: { incident: incident_params.merge(visible_to_roles: [ "", "ops" ]) }
      expect(Incident.last.visible_to_roles).to eq([ "ops" ])
    end

    it "records dispensed medication on a medical incident" do
      expect {
        post admin_event_incidents_path(event), params: {
          incident: medical_params.merge(
            medication_dispensed: "1",
            medications_attributes: { "0" => { name: "Paracetamol", dose: "2 x 500mg", notes: "After lunch" } }
          )
        }
      }.to change(IncidentMedication, :count).by(1)

      incident = Incident.last
      expect(response).to redirect_to(admin_event_incident_path(event, incident))
      expect(incident.medication_dispensed).to be(true)

      get admin_event_incident_path(event, incident)
      expect(response.body).to include("Paracetamol", "2 x 500mg", "After lunch")
    end

    it "rejects a medical incident without a participant or staff member" do
      expect {
        post admin_event_incidents_path(event), params: { incident: incident_params.merge(category: "medical") }
      }.not_to change(Incident, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Medical incidents must be linked to at least one participant")
      expect(response.body).to include("Medical incidents must be linked to at least one staff member")
    end
  end

  describe "PATCH update" do
    let!(:incident) { create(:incident, event: event, reported_by: event_admin, severity: "s2", visible_to_roles: %w[event_admin]) }

    it "files the entry with HQ when it's raised to S1" do
      expect {
        patch admin_event_incident_path(event, incident), params: { incident: { severity: "s1" }, hq_report: hq_report_params }
      }.to change(IncidentReport, :count).by(1)

      expect(incident.reload).to be_filed_with_hq
      expect(incident.hq_report.priority).to eq("s1")
      expect(flash[:notice]).to eq("Incident updated and filed with Hack Club HQ.")
    end

    it "refuses a registration for another event and shows the form again" do
      other_registration = create(:participant_event, event: create(:event))

      patch admin_event_incident_path(event, incident), params: { incident: { participant_event_ids: [ other_registration.id ] } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Participants must be registered for this event")
      expect(incident.reload.participant_event_ids).to be_empty
    end

    it "keeps the level unchanged when the HQ report would be invalid" do
      patch admin_event_incident_path(event, incident), params: { incident: { severity: "s0" }, hq_report: { reporter_phone: "" } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(incident.reload.severity).to eq("s2")
    end

    it "does not file a second report for an entry already filed" do
      incident.update!(severity: "s1")
      IncidentHqFiling.new(incident: incident, user: event_admin, reporter_phone: "+14155550177").call

      expect {
        patch admin_event_incident_path(event, incident), params: { incident: { severity: "s0" } }
      }.not_to change(IncidentReport, :count)
      expect(response).to redirect_to(admin_event_incident_path(event, incident))
    end

    it "doesn't demand a report to edit an S0 logged before filing was automatic" do
      incident.update_columns(severity: "s0")

      expect {
        patch admin_event_incident_path(event, incident), params: { incident: { status: "closed" } }
      }.not_to change(IncidentReport, :count)
      expect(incident.reload.status).to eq("closed")
    end

    it "leaves no escalate route behind" do
      expect {
        Rails.application.routes.recognize_path("#{admin_event_incident_path(event, incident)}/escalate", method: :post)
      }.to raise_error(ActionController::RoutingError)
    end
  end

  describe "occurred_at on the event's clock" do
    let(:event) { create(:event, starts_at: 1.day.ago, ends_at: 1.day.from_now, timezone: "Eastern Time (US & Canada)") }

    def log_incident(occurred_at)
      create(:incident, event: event, reported_by: event_admin, visible_to_roles: %w[event_admin], occurred_at: occurred_at)
    end

    it "reads a typed time in the event's time zone" do
      post admin_event_incidents_path(event), params: { incident: incident_params.merge(occurred_at: "2026-07-12T21:30") }

      incident = Incident.last
      expect(incident.occurred_at).to eq(Time.utc(2026, 7, 13, 1, 30))
      expect(incident.times_in_event_zone).to be(true)
    end

    it "gives HQ the event-local time when filing an S1 in the same go" do
      post admin_event_incidents_path(event), params: {
        incident: incident_params.merge(severity: "s1", occurred_at: "2026-07-12T21:30"), hq_report: hq_report_params
      }

      expect(Incident.last.hq_report.details).to include("Occurred at: 2026-07-12 21:30 EDT")
    end

    it "updates the time on the event's clock" do
      incident = log_incident("2026-07-12T21:30")

      patch admin_event_incident_path(event, incident), params: { incident: { occurred_at: "2026-07-12T22:15" } }

      expect(response).to redirect_to(admin_event_incident_path(event, incident))
      expect(incident.reload.occurred_at).to eq(Time.utc(2026, 7, 13, 2, 15))
    end

    it "moves a legacy row onto the event's clock when its form is saved" do
      incident = log_incident(nil)
      incident.update_columns(occurred_at: Time.utc(2026, 7, 12, 21, 30), times_in_event_zone: false)

      get edit_admin_event_incident_path(event, incident)
      prefill = Nokogiri::HTML(response.body).at_css("input[name='incident[occurred_at]']")["value"]
      expect(prefill).to eq("2026-07-12T21:30")

      patch admin_event_incident_path(event, incident), params: { incident: { occurred_at: prefill } }

      incident.reload
      expect(incident.times_in_event_zone).to be(true)
      expect(incident.local_time(:occurred_at).strftime("%Y-%m-%d %H:%M %Z")).to eq("2026-07-12 21:30 EDT")
    end

    it "does not tell Slack an untouched time was edited" do
      incident = log_incident("2026-07-12T21:30")
      incident.update_columns(slack_message_ts: "1700000000.000100")

      expect {
        patch admin_event_incident_path(event, incident), params: {
          incident: { occurred_at: incident.local_time_field_value(:occurred_at), summary: "Pushing in the queue" }
        }
      }.to have_enqueued_job(SendIncidentUpdateToSlackJob).with { |_incident_id, _user_id, changes|
        expect(changes.keys).to include("summary")
        expect(changes.keys).not_to include("occurred_at", "times_in_event_zone")
      }
    end

    {
      "the console" => { console: true, show: "July 12, 2026, 21:30 (UTC-4:00)", index: "July 12, 2026, 21:30 (UTC-4:00)" }
    }.each do |ui, expected|
      context "in #{ui}" do
        it "prefills and labels the field on the event's clock, in 24-hour time" do
          incident = log_incident("2026-07-12T21:30")

          get edit_admin_event_incident_path(event, incident)

          page = Nokogiri::HTML(response.body)
          field = page.at_css("input[name='incident[occurred_at]']")
          expect(field["value"]).to eq("2026-07-12T21:30")
          expect(field["lang"]).to eq("en-GB")
          expect(page.text).to include("In the event's time zone: Eastern Time (US & Canada).")
        end

        it "shows the time on the event's clock" do
          incident = log_incident("2026-07-12T21:30")

          get admin_event_incident_path(event, incident)
          expect(response.body).to include(expected[:show])

          get admin_event_incidents_path(event)
          expect(response.body).to include(expected[:index])
        end

        it "keeps showing a legacy row on UTC" do
          incident = log_incident(nil)
          incident.update_columns(occurred_at: Time.utc(2026, 7, 12, 21, 30), times_in_event_zone: false)

          get admin_event_incident_path(event, incident)
          expect(response.body).to include(expected[:show].sub("UTC-4:00", "UTC+0:00"))
        end
      end
    end
  end

  describe "GET new" do
    it "doesn't list the event's participants to read-only staff" do
      participant_event
      other_event = create(:event)
      viewer = create(:user, email: "ro-elsewhere-incidents@example.com")
      EventRoleAssignment.create!(user: viewer, event: event, role: "read_only")
      EventRoleAssignment.create!(user: viewer, event: other_event, role: "event_admin")

      get new_admin_event_incident_path(event)
      expect(response.body).to include(participant_event.participant.email)

      sign_in viewer
      get new_admin_event_incident_path(event)
      expect(response.body).not_to include(participant_event.participant.email)
    end

    it "pre-ticks only the safeguarding lead role" do
      get new_admin_event_incident_path(event)
      expect(response.body).to include('value="safeguarding_lead" checked')
      expect(response.body).not_to include('value="event_admin" checked')
    end

    it "renders the medication fields" do
      get new_admin_event_incident_path(event)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("incident[medication_dispensed]")
      expect(response.body).to include("incident[medications_attributes][NEW_RECORD][name]")
    end
  end
end
