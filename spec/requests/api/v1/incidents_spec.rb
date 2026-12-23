require "rails_helper"

RSpec.describe "Api::V1::Incidents", type: :request do
  include ActiveJob::TestHelper

  let(:event) { create(:event, starts_at: 1.day.ago, ends_at: 1.day.from_now) }

  def staff(role, email)
    create(:user, name: role.humanize, email: email).tap do |user|
      EventRoleAssignment.create!(user: user, event: event, role: role)
    end
  end

  def headers_for(user)
    { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }
  end

  let(:event_admin) { staff("event_admin", "ea-api-incidents@example.com") }
  let(:ops) { staff("ops", "ops-api-incidents@example.com") }
  let(:headers) { headers_for(event_admin) }
  let(:json) { JSON.parse(response.body) }

  let(:incident_params) do
    { category: "behavior", severity: "s2", status: "open", summary: "Shoving in the queue",
      details: "Two attendees shoved each other.", visible_to_roles: [ "event_admin" ] }
  end
  let(:hq_report_params) { { reporter_phone: "+14155550177", emergency_services_called: false } }

  describe "GET index" do
    it "lists only the incidents the caller's roles can see" do
      shared = create(:incident, event: event, visible_to_roles: [ "ops" ])
      create(:incident, event: event, visible_to_roles: [ "safeguarding_lead" ])

      get api_v1_event_incidents_path(event), headers: headers_for(ops)

      expect(response).to have_http_status(:ok)
      expect(json["incidents"].map { |i| i["id"] }).to eq([ shared.id ])
    end

    it "refuses someone with no role on the event" do
      outsider = create(:user, email: "outsider-api-incidents@example.com")
      get api_v1_event_incidents_path(event), headers: headers_for(outsider)

      expect(response).to have_http_status(:forbidden)
    end

    it "refuses an event API key" do
      event.generate_api_key!
      get api_v1_event_incidents_path(event), headers: { "Authorization" => "Bearer #{event.api_key}" }

      expect(response).to have_http_status(:forbidden)
    end
  end

  describe "GET options" do
    it "offers the scale, roles and the people on the event" do
      pe = create(:participant_event, event: event)
      ops

      get options_api_v1_event_incidents_path(event), headers: headers

      expect(response).to have_http_status(:ok)
      expect(json["levels"].map { |l| l["value"] }).to eq(%w[s0 s1 s2 s3])
      expect(json["default_visible_to_roles"]).to eq(Incident::DEFAULT_VISIBLE_TO_ROLES)
      expect(json["participants"].map { |p| p["id"] }).to eq([ pe.id ])
      expect(json["staff"].map { |s| s["id"] }).to contain_exactly(event_admin.id, ops.id)
    end

    it "gives read-only staff the form without the event's participants" do
      person = create(:participant, legal_first_name: "Marlow", email: "marlow@example.com")
      create(:participant_event, event: event, participant: person)

      get options_api_v1_event_incidents_path(event), headers: headers_for(staff("read_only", "ro-api-incidents@example.com"))

      expect(response).to have_http_status(:ok)
      expect(json["levels"]).to be_present
      expect(json["participants"]).to eq([])
      expect(response.body).not_to include("Marlow", "marlow@example.com")
    end
  end

  describe "POST create" do
    it "logs an incident reported by the caller without involving HQ" do
      expect {
        post api_v1_event_incidents_path(event), params: { incident: incident_params }, headers: headers, as: :json
      }.to change(Incident, :count).by(1).and not_change(IncidentReport, :count)

      expect(response).to have_http_status(:created)
      expect(Incident.last.reported_by).to eq(event_admin)
      expect(json["incident"]).to include("summary" => "Shoving in the queue", "hq_report" => nil)
      expect(AuditLog.where(record: Incident.last, action: :record_create)).to exist
    end

    it "files an S1 with HQ on save, without posting to the fire department" do
      expect {
        post api_v1_event_incidents_path(event),
          params: { incident: incident_params.merge(severity: "s1"), hq_report: hq_report_params }, headers: headers, as: :json
      }.to change(IncidentReport, :count).by(1)
        .and have_enqueued_job(SendIncidentReportToSlackJob)
        .and not_have_enqueued_job(SendIncidentToSlackJob)

      expect(Incident.last.hq_report).to have_attributes(priority: "s1", reporter_phone: "+14155550177")
      expect(json["notice"]).to eq("Incident logged and filed with Hack Club HQ.")
    end

    it "ignores an old build's escalate flag on an S2 and takes its escalation params for an S0" do
      expect {
        post api_v1_event_incidents_path(event),
          params: { incident: incident_params, escalate: true, escalation: hq_report_params }, headers: headers, as: :json
      }.not_to change(IncidentReport, :count)

      post api_v1_event_incidents_path(event),
        params: { incident: incident_params.merge(severity: "s0"), escalate: false, escalation: nil, hq_report: nil }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["errors"].join).to include("HQ report:")

      post api_v1_event_incidents_path(event),
        params: { incident: incident_params.merge(severity: "s0"), escalate: true, escalation: hq_report_params }, headers: headers, as: :json
      expect(response).to have_http_status(:created)
      expect(Incident.last.hq_report.reporter_phone).to eq("+14155550177")
    end

    it "saves nothing when an S0/S1 entry's HQ report is invalid" do
      expect {
        post api_v1_event_incidents_path(event),
          params: { incident: incident_params.merge(severity: "s1"), hq_report: { reporter_phone: "" } }, headers: headers, as: :json
      }.not_to change(Incident, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["errors"].join).to include("HQ report:")
    end

    it "tells old builds they can't escalate" do
      post api_v1_event_incidents_path(event), params: { incident: incident_params }, headers: headers, as: :json
      expect(json["incident"]["permissions"]).to include("escalate" => false)
    end

    it "holds medical incidents to their links" do
      post api_v1_event_incidents_path(event), params: { incident: incident_params.merge(category: "medical") }, headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["errors"]).to include("Medical incidents must be linked to at least one participant")
    end
  end

  describe "GET show" do
    it "gives a reporter outside the shared roles a receipt, not the casework" do
      incident = create(:incident, event: event, reported_by: ops, visible_to_roles: [ "event_admin" ], actions_taken: "Called parents")
      incident.comments.create!(user: event_admin, body: "Handled")

      get api_v1_event_incident_path(event, incident), headers: headers_for(ops)

      expect(response).to have_http_status(:ok)
      expect(json["incident"]).to include("actions_taken" => nil, "timeline" => [])
      expect(json["incident"]["permissions"]).to include("update" => false, "comment" => true, "view_casework" => false)
    end

    it "shows the medication given to the roles it's shared with, not to a reporter outside them" do
      incident = create(:incident, event: event, reported_by: ops, visible_to_roles: [ "event_admin" ], category: "medical",
        participant_events: [ create(:participant_event, event: event) ], helping_staff: [ event_admin ], medication_dispensed: true,
        medications_attributes: [ { name: "Paracetamol", dose: "2 x 500mg", notes: "After lunch" } ])

      get api_v1_event_incident_path(event, incident), headers: headers_for(ops)
      expect(json["incident"]).to include("medication_dispensed" => nil, "medications" => [])
      expect(response.body).not_to include("Paracetamol")

      get api_v1_event_incident_path(event, incident), headers: headers
      expect(JSON.parse(response.body)["incident"]["medications"]).to match([ hash_including("name" => "Paracetamol", "dose" => "2 x 500mg") ])
    end

    it "shows the timeline to the roles it's shared with" do
      incident = create(:incident, event: event, actions_taken: "Called parents")
      incident.comments.create!(user: event_admin, body: "Handled", new_status: "closed")

      get api_v1_event_incident_path(event, incident), headers: headers

      expect(json["incident"]["actions_taken"]).to eq("Called parents")
      expect(json["incident"]["timeline"].first).to include("type" => "comment", "body" => "Handled", "new_status" => "closed")
    end
  end

  describe "PATCH update" do
    it "files the entry with HQ when it's raised to S0" do
      incident = create(:incident, event: event, severity: "s2")

      expect {
        patch api_v1_event_incident_path(event, incident), params: { incident: { severity: "s0" }, hq_report: hq_report_params }, headers: headers, as: :json
      }.to change(IncidentReport, :count).by(1).and have_enqueued_job(InitiateEmergencyIncidentCallsJob)

      expect(response).to have_http_status(:ok)
      expect(json["notice"]).to eq("Incident updated and filed with Hack Club HQ.")
    end

    it "updates for a role the incident is shared with" do
      incident = create(:incident, event: event)

      patch api_v1_event_incident_path(event, incident), params: { incident: { status: "in_review" } }, headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(incident.reload.status).to eq("in_review")
    end

    it "refuses a reporter who holds none of its roles" do
      incident = create(:incident, event: event, reported_by: ops, visible_to_roles: [ "event_admin" ])

      patch api_v1_event_incident_path(event, incident), params: { incident: { status: "closed" } }, headers: headers_for(ops), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(incident.reload.status).to eq("open")
    end
  end

  describe "people from outside the event" do
    let(:other_registration) { create(:participant_event, event: create(:event)) }
    let(:outsider) { create(:user, name: "Outside Example", email: "outside-api-incidents@example.com") }

    it "can't be named on a new incident" do
      [ { participant_event_ids: [ other_registration.id ] }, { helping_staff_ids: [ outsider.id ] } ].each do |link|
        expect {
          post api_v1_event_incidents_path(event), params: { incident: incident_params.merge(link) }, headers: headers, as: :json
        }.not_to change(Incident, :count)

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.body).not_to include(other_registration.participant.email, outsider.email)
      end
    end

    it "can't be added to an existing one, and nothing else in that edit is kept" do
      incident = create(:incident, event: event, reported_by: event_admin)
      registration = create(:participant_event, event: event)

      patch api_v1_event_incident_path(event, incident),
        params: { incident: { participant_event_ids: [ registration.id ], helping_staff_ids: [ outsider.id ], status: "closed" } },
        headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["errors"]).to eq([ "Staff who helped must be staff on this event" ])
      expect(response.body).not_to include(outsider.email)
      expect(incident.reload).to have_attributes(participant_event_ids: [], helping_staff_ids: [], status: "open")
    end

    it "leaves the event's own people to be named" do
      incident = create(:incident, event: event, reported_by: event_admin)
      registration = create(:participant_event, event: event)

      patch api_v1_event_incident_path(event, incident),
        params: { incident: { participant_event_ids: [ registration.id ], helping_staff_ids: [ ops.id ] } }, headers: headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(json["incident"]["participants"].map { |p| p["id"] }).to eq([ registration.id ])
      expect(json["incident"]["helping_staff"].map { |s| s["id"] }).to eq([ ops.id ])
    end
  end

  describe "read-only staff the incident is shared with" do
    let(:read_only) { staff("read_only", "ro-api-incidents@example.com") }
    let(:incident) { create(:incident, event: event, summary: "First wording", visible_to_roles: %w[event_admin read_only]) }

    it "can read it but not change it" do
      get api_v1_event_incident_path(event, incident), headers: headers_for(read_only)

      expect(response).to have_http_status(:ok)
      expect(json["incident"]["permissions"]).to include("update" => false, "change_status" => false)

      patch api_v1_event_incident_path(event, incident),
        params: { incident: { summary: "Second wording", visible_to_roles: [ "read_only" ] } }, headers: headers_for(read_only), as: :json

      expect(response).to have_http_status(:forbidden)
      expect(incident.reload).to have_attributes(summary: "First wording", visible_to_roles: %w[event_admin read_only])
    end

    it "can't change its status from the comment box" do
      post api_v1_event_incident_comments_path(event, incident),
        params: { comment: { body: "Noted", new_status: "closed" } }, headers: headers_for(read_only), as: :json

      expect(incident.reload.status).to eq("open")
    end

    it "can change it with a second role that can change the event" do
      EventRoleAssignment.create!(user: read_only, event: event, role: "ops")

      patch api_v1_event_incident_path(event, incident), params: { incident: { status: "in_review" } }, headers: headers_for(read_only), as: :json

      expect(response).to have_http_status(:ok)
    end
  end

  describe "a medical incident logged by read-only staff" do
    let(:read_only) { staff("read_only", "ro-medical-api-incidents@example.com") }
    let(:medical_params) { incident_params.merge(category: "medical", helping_staff_ids: [ ops.id ]) }
    let(:incident) { Incident.last }

    def log_as(user)
      post api_v1_event_incidents_path(event), params: { incident: medical_params }, headers: headers_for(user), as: :json
    end

    def edit(attributes)
      patch api_v1_event_incident_path(event, incident), params: { incident: attributes }, headers: headers, as: :json
    end

    it "is saved without a participant, since they can't see who is registered" do
      expect { log_as(read_only) }.to change(Incident, :count).by(1)

      expect(response).to have_http_status(:created)
      expect(incident).to have_attributes(category: "medical", participant_event_ids: [])
    end

    it "still needs a participant from staff who can see them" do
      expect { log_as(event_admin) }.not_to change(Incident, :count)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "can be handled before and after a handler adds the participant" do
      log_as(read_only)
      # What the reporter may see now doesn't change what was saved then.
      read_only.event_role_assignments.first.update!(role: "ops")

      edit(status: "in_review", participant_event_ids: [])
      expect(response).to have_http_status(:ok)

      registration = create(:participant_event, event: event)
      edit(participant_event_ids: [ registration.id ])
      expect(response).to have_http_status(:ok)

      edit(participant_event_ids: [], status: "closed")
      expect(response).to have_http_status(:unprocessable_entity)
      expect(JSON.parse(response.body)["errors"]).to eq([ "Medical incidents must be linked to at least one participant" ])
      expect(incident.reload).to have_attributes(participant_event_ids: [ registration.id ], status: "in_review")
    end

    it "is held to a participant when a handler makes another incident medical" do
      create(:incident, event: event, helping_staff: [ ops ])

      edit(category: "medical")

      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "POST escalate" do
    it "is gone, and files nothing" do
      incident = create(:incident, event: event)

      expect {
        post escalate_api_v1_event_incident_path(event, incident), params: { escalation: hq_report_params }, headers: headers, as: :json
      }.not_to change(IncidentReport, :count)

      expect(response).to have_http_status(:gone)
      expect(json["error"]).to include("filed with HQ automatically")
    end
  end

  describe "POST comments" do
    it "drops a status change from someone who can't update the incident" do
      incident = create(:incident, event: event, reported_by: ops, visible_to_roles: [ "event_admin" ])

      post api_v1_event_incident_comments_path(event, incident),
        params: { comment: { body: "More detail", new_status: "closed" } }, headers: headers_for(ops), as: :json

      expect(response).to have_http_status(:created)
      expect(incident.reload.status).to eq("open")
      expect(incident.comments.last.body).to eq("More detail")
    end

    it "applies a status change from a handler" do
      incident = create(:incident, event: event)

      post api_v1_event_incident_comments_path(event, incident),
        params: { comment: { body: "Resolved", new_status: "closed" } }, headers: headers, as: :json

      expect(json["incident_status"]).to eq("closed")
    end

    it "refuses an unknown status before writing anything" do
      incident = create(:incident, event: event)

      expect {
        post api_v1_event_incident_comments_path(event, incident),
          params: { comment: { body: "Hmm", new_status: "bogus" } }, headers: headers, as: :json
      }.not_to change(IncidentComment, :count)

      expect(response).to have_http_status(:unprocessable_entity)
    end
  end
end
