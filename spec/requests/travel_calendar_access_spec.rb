require "rails_helper"

# The travel calendar lists every confirmed attendee's journeys, so it is open
# to the people who may see the event's participants and nobody else.
RSpec.describe "Travel calendar access", type: :request, fiat_registrations: true do
  include Devise::Test::IntegrationHelpers

  let(:series) { create(:event_series) }
  let(:event) { create(:event, event_series: series) }
  let(:participant) { create(:participant, legal_first_name: "Juniper", legal_last_name: "Example", preferred_name: nil) }
  let(:participant_event) { create(:participant_event, event: event, participant: participant, status: :complete) }

  before do
    Travel.create!(
      participant_event: participant_event,
      direction: "inbound",
      mode: "car",
      expected_arrival_time: Time.utc(2026, 8, 24, 18),
      origin_address: "12 Example Lane"
    )
  end

  def staff(role)
    create(:event_role_assignment, event: event, role: role).user
  end

  def user_headers(user)
    { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }
  end

  describe "through the API" do
    %w[travel airport_mode].each do |endpoint|
      it "refuses read-only staff on #{endpoint}" do
        [ staff("read_only"), create(:user, global_role: "read_only") ].each do |viewer|
          get "/api/v1/events/#{event.id}/#{endpoint}", headers: user_headers(viewer)

          expect(response).to have_http_status(:forbidden)
          expect(response.body).not_to include("Juniper", "Example Lane")
        end
      end
    end

    %w[event_admin ops safeguarding_lead].each do |role|
      it "shows #{role} staff the calendar with pickup addresses" do
        get "/api/v1/events/#{event.id}/travel", headers: user_headers(staff(role))

        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["entries"].sole).to include("participantName" => "Juniper Example", "route" => "12 Example Lane")
      end
    end

    it "shows limited staff the calendar without the pickup address" do
      get "/api/v1/events/#{event.id}/travel", headers: user_headers(staff("limited"))

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["entries"].sole).to include("participantName" => "Juniper Example", "route" => "Address hidden")
    end

    it "shows series members and global admins the calendar" do
      organizer = create(:series_role_assignment, event_series: series, role: "organizer").user

      [ organizer, create(:user, global_role: "global_admin") ].each do |viewer|
        get "/api/v1/events/#{event.id}/travel", headers: user_headers(viewer)

        expect(response).to have_http_status(:ok)
      end
    end
  end

  describe "in the admin" do
    it "refuses read-only staff and doesn't link them to it" do
      viewer = staff("read_only")
      create(:event_role_assignment, user: viewer, event: create(:event), role: "ops")

      [ viewer, create(:user, global_role: "read_only") ].each do |user|
        sign_in user

        get admin_event_travel_path(event)
        expect(response).to have_http_status(:redirect)
        expect(response.body).not_to include("Juniper", "Example Lane")

        get admin_event_dashboard_path(event.slug)
        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include(admin_event_travel_path(event))
      end
    end

    it "shows it, and the link to it, to staff who may see participants" do
      organizer = create(:series_role_assignment, event_series: series, role: "organizer").user

      [ staff("event_admin"), staff("ops"), staff("limited"), staff("safeguarding_lead"), organizer ].each do |user|
        sign_in user

        get admin_event_travel_path(event)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Juniper Example")

        get admin_event_dashboard_path(event.slug)
        expect(response.body).to include(admin_event_travel_path(event))
      end
    end
  end
end
