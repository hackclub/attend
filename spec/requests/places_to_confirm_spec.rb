require "rails_helper"

# Adding someone to an event only takes their email, so until they confirm
# they're working it the event sees that email and nothing more.
RSpec.describe "Confirming a place at an event", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:series) { create(:event_series, name: "Example Series") }
  let(:event) { create(:event, name: "Example Summit", event_series: series) }
  let(:organizer) { create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: "event_admin") } }
  let(:series_owner) { create(:user).tap { |user| create(:series_role_assignment, user: user, event_series: series, role: "owner") } }
  let(:person) { create(:user, email: "robin@example.com", name: "Robin Vale") }
  let(:details) { [ "Robin Vale", "Parent of Example Participant", "202-555-0143", "2025550143", "Ineligible" ] }

  before do
    create(:training_badge, name: "Example Badge", required_roles: [ TrainingBadge::EVERYONE ])
    create(:staff_profile, user: person)
    allow(TrainingDisclosure).to receive(:ineligible_user_ids) { |ids| Array(ids) & [ person.id ] }
  end

  def add_as(user, kind)
    sign_in user
    case kind
    when :staff then post admin_event_staff_index_path(event), params: { email: person.email, event_role_assignment: { role: "ops" } }
    when :volunteer then post admin_event_volunteers_path(event), params: { email: person.email }
    when :setup then post admin_event_setup_team_path(event), params: { email: person.email, event_role_assignment: { role: "ops" } }
    when :series then post admin_series_members_path(series), params: { email: person.email, series_role_assignment: { role: "organizer" } }
    end
  end

  def staff_page_for(user)
    sign_in user
    get admin_event_staff_index_path(event)
    CGI.unescapeHTML(response.body)
  end

  { staff: :organizer, volunteer: :organizer, setup: :organizer, series: :series_owner }.each do |kind, adder|
    it "shows the event only the email of someone added through the #{kind} form, until they confirm" do
      add_as(send(adder), kind)

      page = staff_page_for(organizer)
      expect(page).to include("robin@example.com", "Waiting for them to confirm")
      details.each { |detail| expect(page).not_to include(detail) }
      expect(page).not_to include("not eligible to work this event")

      sign_in person
      get edit_staff_profile_path
      expect(response.body).to include("Are you working these?", kind == :series ? "Example Series" : "Example Summit")
      place = person.places_to_confirm.sole
      patch place_staff_profile_path(kind: { EventVolunteer => "volunteer", SeriesRoleAssignment => "series" }.fetch(place.class, "staff"), id: place.id)

      page = staff_page_for(organizer)
      expect(page).to include("Robin Vale", "Parent of Example Participant", "Ineligible")
      expect(page).not_to include("Waiting for them to confirm")
    end
  end

  it "hides their name on the series members page and the event dashboard and incident form too" do
    add_as(series_owner, :series)
    get admin_series_members_path(series)
    expect(response.body).to include("robin@example.com", "Waiting for them to confirm")
    expect(response.body).not_to include("Robin Vale")

    add_as(organizer, :staff)
    [ admin_event_dashboard_path(event), new_admin_event_incident_path(event) ].each do |path|
      get path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("robin@example.com")
      expect(response.body).not_to include("Robin Vale")
    end
  end

  it "keeps their name off incidents and scans they're picked for, also once they've been taken off the event" do
    add_as(organizer, :staff)
    registration = create(:participant_event, event: event)
    incident = create(:incident, event: event, reported_by: organizer, helping_staff: [ person ])
    registration.scans.create!(scan_context: event.scan_contexts.first, user: person, scanned_at: Time.current)
    api_headers = { "Authorization" => "Bearer #{MobileToken.generate_for(organizer).token}" }

    2.times do
      [ admin_event_incident_path(event, incident), history_admin_event_scans_path(event), admin_event_scans_path(event),
        admin_event_participant_path(event, registration) ].each do |path|
        get path
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("robin@example.com")
        expect(response.body).not_to include("Robin Vale")
      end

      get "/api/v1/events/#{event.id}/incidents/#{incident.id}", headers: api_headers
      expect(response.parsed_body["incident"]["helping_staff"].sole).to include("name" => "robin@example.com")

      person.event_role_assignments.destroy_all
    end

    create(:event_role_assignment, user: person, event: event, role: "ops")
    get history_admin_event_scans_path(event)
    expect(response.body).to include("Robin Vale")
  end

  it "removes them, and any access, when they say they aren't working it" do
    add_as(organizer, :staff)
    place = person.places_to_confirm.sole
    expect(person.reload.can_access_event?(event)).to be(true)

    sign_in person
    delete place_staff_profile_path(kind: "staff", id: place.id)

    expect(response).to redirect_to(edit_staff_profile_path)
    expect(EventRoleAssignment.exists?(place.id)).to be(false)
  end

  describe "declining a place they issued API keys through" do
    def key_works?(token)
      get "/api/v1/events/#{event.id}/participants/roster", headers: { "Authorization" => "Bearer #{token.token}" }
      response.status == 200
    end

    it "revokes the keys for the event" do
      place = create(:event_role_assignment, user: person, event: event, role: "event_admin", pending_acceptance: true)
      key = EventApiToken.generate_for(event, user: person, name: "badges")
      colleague_key = EventApiToken.generate_for(event, user: organizer, name: "shuttles")
      sign_in person

      delete place_staff_profile_path(kind: "staff", id: place.id)

      expect(response).to redirect_to(edit_staff_profile_path)
      expect(flash[:notice]).to include("removed from Example Summit", key.name)
      expect(key_works?(key)).to be(false)
      expect(key_works?(colleague_key)).to be(true)
      expect(AuditLog.where(action: "revoke", actor: person, event: event).pluck(:record_id)).to eq([ key.id ])
    end

    it "takes their event admin roles and keys when the place is on the series" do
      place = create(:series_role_assignment, user: person, event_series: series, role: "owner", pending_acceptance: true)
      event_role = create(:event_role_assignment, user: person, event: event, role: "event_admin", pending_acceptance: true)
      keys = [ SeriesApiToken.generate_for(series, user: person, name: "series"), EventApiToken.generate_for(event, user: person, name: "badges") ]
      sign_in person

      delete place_staff_profile_path(kind: "series", id: place.id)

      expect(flash[:notice]).to include("no longer an event admin on Example Summit", *keys.map(&:name))
      expect(person.reload.can_access_event?(event)).to be(false)
      expect(keys.map { |key| key_works?(key) }).to eq([ false, false ])
      expect(AuditLog.where(action: "revoke", actor: person).pluck(:record_id)).to match_array(keys.map(&:id))
      expect(AuditLog.where(action: "remove_team_member", actor: person, record_id: event_role.id)).to exist
    end

    it "keeps an event admin role they had confirmed before the series added them, and that event's keys" do
      earlier_role = create(:event_role_assignment, user: person, event: event, role: "event_admin", created_at: 2.months.ago)
      earlier_key = EventApiToken.generate_for(event, user: person, name: "badges")
      place = create(:series_role_assignment, user: person, event_series: series, role: "owner", pending_acceptance: true, created_at: 1.week.ago)
      later_event = create(:event, name: "Second Summit", event_series: series)
      later_role = create(:event_role_assignment, user: person, event: later_event, role: "event_admin")
      unconfirmed_event = create(:event, name: "Third Summit", event_series: series)
      unconfirmed_role = create(:event_role_assignment, user: person, event: unconfirmed_event, role: "event_admin",
        pending_acceptance: true, created_at: 2.months.ago)
      later_key = EventApiToken.generate_for(later_event, user: person, name: "later")
      series_key = SeriesApiToken.generate_for(series, user: person, name: "series")
      sign_in person

      delete place_staff_profile_path(kind: "series", id: place.id)

      notice = flash[:notice]
      expect(EventRoleAssignment.where(id: [ earlier_role, later_role, unconfirmed_role ])).to contain_exactly(earlier_role)
      expect(key_works?(earlier_key)).to be(true)
      expect([ later_key, series_key ].map { |key| key.reload.revoked? }).to eq([ true, true ])
      expect(person.reload.event_admin_for?(event)).to be(true)
      expect(notice).to include("Second Summit", "Third Summit", later_key.name, series_key.name)
      expect(notice).not_to include("Example Summit")
      expect(notice).not_to include(earlier_key.name)
    end

    it "removes a volunteer place" do
      place = create(:event_volunteer, user: person, event: event, pending_acceptance: true)
      sign_in person

      delete place_staff_profile_path(kind: "volunteer", id: place.id)

      expect(EventVolunteer.exists?(place.id)).to be(false)
    end
  end

  it "only lets the person themselves answer" do
    add_as(organizer, :volunteer)
    place = person.places_to_confirm.sole

    sign_in organizer
    patch place_staff_profile_path(kind: "volunteer", id: place.id)

    expect(place.reload).to be_pending_acceptance
  end

  it "asks them in the email and on their admin pages" do
    perform_enqueued_jobs { add_as(organizer, :staff) }

    email = ActionMailer::Base.deliveries.find { |mail| mail.to == [ "robin@example.com" ] }
    expect(email.text_part.body.to_s).to include("/staff-profile")
    expect(email.html_part.body.to_s).to include("/staff-profile")

    sign_in person
    get admin_event_dashboard_path(event)
    expect(response.body).to include('data-testid="places-to-confirm-banner"')
  end

  it "doesn't ask someone to confirm a place they gave themselves, or one from before this was asked" do
    sign_in organizer
    post admin_event_volunteers_path(event), params: { email: organizer.email }
    create(:event_role_assignment, user: person, event: event, role: "ops")

    expect(organizer.places_to_confirm + person.places_to_confirm).to be_empty
    expect(staff_page_for(organizer)).to include("Robin Vale")
  end

  it "still shows global admins who they are" do
    add_as(organizer, :staff)

    expect(staff_page_for(create(:user, global_role: "global_admin"))).to include("Robin Vale", "Waiting for them to confirm")
  end

  describe "through the API" do
    let(:admin_headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(organizer).token}" } }
    let(:key_headers) { { "Authorization" => "Bearer #{EventApiToken.generate_for(event, user: organizer, name: "Integration").token}" } }

    it "answers the same for a new volunteer whether or not they're known" do
      [ admin_headers, key_headers ].each do |headers|
        entries = [ "robin@example.com", "nobody.yet@example.com" ].map do |email|
          EventVolunteer.where(event: event).destroy_all
          post "/api/v1/events/#{event.id}/volunteers", params: { email: email }, headers: headers
          expect(response).to have_http_status(:created)
          body = response.parsed_body
          expect(body.keys).to eq([ "volunteer" ])
          expect(body["volunteer"]["user"]).to include("email" => email, "name" => nil)
          body["volunteer"].slice("confirmed", "training")
        end

        expect(entries).to all(eq("confirmed" => false, "training" => { "state" => "unconfirmed", "missing" => [] }))
      end
    end

    it "keeps ineligibility from API keys once they've confirmed, and shows it to event admins" do
      event.event_volunteers.create!(user: person)

      states = [ admin_headers, key_headers ].map do |headers|
        get "/api/v1/events/#{event.id}/volunteers", headers: headers
        response.parsed_body["volunteers"].sole.dig("training", "state")
      end

      expect(states).to eq(%w[ineligible untrained])
    end

    it "holds back a new staff member's name and whether they're a global admin" do
      post "/api/v1/events/#{event.id}/staff", params: { email: person.email, role: "ops" }, headers: key_headers

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.keys).to eq([ "staff_member" ])
      expect(response.parsed_body["staff_member"]).to include("confirmed" => false,
        "user" => { "id" => person.id, "email" => person.email, "name" => nil, "global_admin" => nil })

      get "/api/v1/events/#{event.id}/staff", headers: admin_headers
      expect(response.body).not_to include("Robin Vale")
    end
  end

  it "doesn't count an event made with their series key as confirming" do
    owner = create(:series_role_assignment, user: person, event_series: series, role: "owner", pending_acceptance: true).user
    key = SeriesApiToken.generate_for(series, user: owner, name: "Integration").token

    post "/api/v1/series/#{series.slug}/events", params: { event: { name: "Second Summit", support_email: "summit@hackclub.com" } },
      headers: { "Authorization" => "Bearer #{key}" }

    created = Event.find_by!(name: "Second Summit")
    expect(created.unconfirmed_worker_ids).to eq([ person.id ].to_set)
  end
end
