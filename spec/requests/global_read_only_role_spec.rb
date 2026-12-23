require "rails_helper"

# The global read-only role is read_only on every event without an
# EventRoleAssignment on any of them: it lists and opens every event, and
# changes nothing. The pages that aren't about one event stay global admins'.
RSpec.describe "Global read-only role", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:user) { create(:user, global_role: "read_only") }
  let!(:event) { create(:event, name: "Juice Shanghai") }
  let!(:other_event) { create(:event, name: "Scrapyard Boston") }
  let(:participant_event) { create(:participant_event, event: event, status: :complete) }

  describe "on the web" do
    before { sign_in user }

    it "gets into the admin and lists every event" do
      get admin_root_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Juice Shanghai", "Scrapyard Boston")
    end

    it "can open an event it holds no role on" do
      get admin_event_scan_contexts_path(event)

      expect(response).to have_http_status(:ok)
    end

    it "cannot edit the event" do
      expect {
        patch "/admin/events/#{event.slug}", params: { event: { name: "Renamed" } }
      }.not_to change { event.reload.name }
    end

    it "cannot record a scan" do
      context = event.scan_contexts.find_by!(checks_in: true)

      expect {
        post "/admin/events/#{event.slug}/scans", params: { participant_id: participant_event.id, scan_context_id: context.id }
      }.not_to change(Scan, :count)
    end

    it "cannot draft a broadcast" do
      expect {
        post "/admin/events/#{event.slug}/messages",
          params: { message: { subject: "Hi", body: "Hello", audience: "all", channels: [ "email" ] } }
      }.not_to change(Message, :count)
    end

    it "stays out of the global admin pages" do
      get admin_users_path

      expect(response).not_to have_http_status(:ok)
    end
  end

  describe "on the API" do
    let(:headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" } }

    it "lists every event as read_only" do
      get api_v1_events_path, headers: headers

      events = JSON.parse(response.body)["events"]
      expect(events.map { |e| e["id"] }).to contain_exactly(event.id, other_event.id)
      expect(events.map { |e| e["role"] }.uniq).to eq([ "read_only" ])
    end

    it "can read an event's broadcasts but not draft one" do
      get "/api/v1/events/#{event.id}/messages", headers: headers
      expect(response).to have_http_status(:ok)

      expect {
        post "/api/v1/events/#{event.id}/messages",
          params: { message: { subject: "Hi", body: "Hello", audience: "all", channels: [ "email" ] } },
          headers: headers, as: :json
      }.not_to change(Message, :count)
      expect(response).to have_http_status(:forbidden)
    end
  end
end
