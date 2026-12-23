require "rails_helper"

# Taking someone off an event or a series takes the API keys they issued and
# the event admin roles that came with membership too.
RSpec.describe "Access of removed staff and series members", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:global_admin) { create(:user, global_role: "global_admin") }
  let(:series) { create(:event_series) }

  def key_works?(event, key)
    get "/api/v1/events/#{event.id}/participants/roster", headers: { "Authorization" => "Bearer #{key}" }
    response.status == 200
  end

  describe "removing an event admin" do
    let(:event) { create(:event) }
    let(:assignment) { create(:event_role_assignment, event: event, role: "event_admin") }
    let(:leaver) { assignment.user }
    let!(:key) { EventApiToken.generate_for(event, user: leaver, name: "badges") }
    let!(:colleague_key) do
      EventApiToken.generate_for(event, user: create(:event_role_assignment, event: event, role: "event_admin").user, name: "shuttles")
    end

    it "revokes the keys they issued from the staff page, and says so" do
      sign_in global_admin
      expect(key_works?(event, key.token)).to be(true)

      delete admin_event_staff_path(event_slug: event.slug, id: assignment.id)

      expect(flash[:notice]).to include("Staff member removed.", key.name)
      expect(key_works?(event, key.token)).to be(false)
      expect(key_works?(event, colleague_key.token)).to be(true)
      expect(AuditLog.where(action: "revoke", record_type: "EventApiToken", record_id: key.id, actor: global_admin)).to exist
    end

    it "revokes them from the setup wizard" do
      sign_in global_admin

      delete admin_event_setup_team_member_path(event, assignment)

      expect(key_works?(event, key.token)).to be(false)
      expect(key_works?(event, colleague_key.token)).to be(true)
    end

    it "revokes them through the API" do
      delete "/api/v1/events/#{event.id}/staff/#{assignment.id}",
        headers: { "Authorization" => "Bearer #{MobileToken.generate_for(global_admin).token}" }

      expect(response).to have_http_status(:no_content)
      expect(key_works?(event, key.token)).to be(false)
      expect(key_works?(event, colleague_key.token)).to be(true)
      expect(AuditLog.where(action: "revoke", record_id: key.id)).to exist
    end

    it "keeps the keys while they still run the event" do
      other_role = create(:event_role_assignment, event: event, user: leaver, role: "ops")
      sign_in global_admin

      delete admin_event_staff_path(event_slug: event.slug, id: other_role.id)

      expect(flash[:notice]).to eq("Staff member removed.")
      expect(key_works?(event, key.token)).to be(true)
    end

    it "keeps the keys working when the account is deleted" do
      leaver.destroy!

      expect(key_works?(event, key.token)).to be(true)
    end
  end

  describe "changing an event admin to a lesser role" do
    let(:event) { create(:event) }
    let(:assignment) { create(:event_role_assignment, event: event, role: "event_admin") }
    let(:person) { assignment.user }
    let!(:key) { EventApiToken.generate_for(event, user: person, name: "badges") }

    def change_on_staff_page(role, headers: {})
      patch admin_event_staff_path(event_slug: event.slug, id: assignment.id),
        params: { event_role_assignment: { role: role } }, headers: headers
    end

    it "revokes the keys they issued from the staff page, and says so" do
      sign_in global_admin
      get admin_event_staff_index_path(event_slug: event.slug)
      expect(response.body).to include("API keys they issued for this event stop working")

      change_on_staff_page("read_only")

      expect(flash[:notice]).to include("is now Read Only", key.name)
      expect(key_works?(event, key.token)).to be(false)
      expect(AuditLog.where(action: "revoke", record_id: key.id, actor: global_admin)).to exist
      expect(AuditLog.where(action: "update", record_id: assignment.id)).to exist
    end

    it "names them in the inline edit's answer" do
      sign_in global_admin

      change_on_staff_page("ops", headers: { "Accept" => "text/vnd.turbo-stream.html, text/html" })

      expect(response.body).to include("Role changed to Ops.", key.name)
      expect(key_works?(event, key.token)).to be(false)
    end

    it "revokes them through the API" do
      patch "/api/v1/events/#{event.id}/staff/#{assignment.id}", params: { role: "ops" },
        headers: { "Authorization" => "Bearer #{MobileToken.generate_for(global_admin).token}" }

      expect(response).to have_http_status(:ok)
      expect(key_works?(event, key.token)).to be(false)
      expect(AuditLog.where(action: "revoke", record_id: key.id)).to exist
    end

    it "keeps them while the person still runs the event" do
      person.update!(global_role: "global_admin")
      sign_in global_admin

      change_on_staff_page("ops")

      expect(assignment.reload.role).to eq("ops")
      expect(flash[:notice]).not_to include("revoked")
      expect(key_works?(event, key.token)).to be(true)
    end

    it "keeps them when the change is refused" do
      create(:event_role_assignment, event: event, user: person, role: "ops")
      sign_in global_admin

      change_on_staff_page("ops")

      expect(assignment.reload.role).to eq("event_admin")
      expect(key_works?(event, key.token)).to be(true)
    end
  end

  describe "removing a series member" do
    let(:event) { create(:event, event_series: series, name: "Maple Meetup") }
    let(:membership) { create(:series_role_assignment, :owner, event_series: series) }
    let(:leaver) { membership.user }
    let!(:created_role) { create(:event_role_assignment, event: event, user: leaver, role: "event_admin") }
    let!(:series_key) { SeriesApiToken.generate_for(series, user: leaver, name: "series-ops") }
    let!(:event_key) { EventApiToken.generate_for(event, user: leaver, name: "badges") }

    before { sign_in global_admin }

    it "takes their event admin roles and the keys they issued" do
      remaining_owner = create(:series_role_assignment, :owner, event_series: series).user
      colleague_key = SeriesApiToken.generate_for(series, user: remaining_owner, name: "shuttles")

      delete admin_series_member_path(series, membership)

      expect(leaver.reload.can_access_event?(event)).to be(false)
      expect(key_works?(event, series_key.token)).to be(false)
      expect(key_works?(event, event_key.token)).to be(false)
      expect(key_works?(event, colleague_key.token)).to be(true)
      expect(flash[:notice]).to include("Maple Meetup", series_key.name, event_key.name)
      expect(AuditLog.where(action: "remove_team_member", record_id: created_role.id, event: event)).to exist
      expect(AuditLog.where(action: "revoke").pluck(:record_id)).to contain_exactly(series_key.id, event_key.id)
    end

    it "leaves their roles outside the series, and other roles inside it, alone" do
      elsewhere = create(:event_role_assignment, event: create(:event), user: leaver, role: "event_admin")
      elsewhere_key = EventApiToken.generate_for(elsewhere.event, user: leaver, name: "elsewhere")
      by_hand = create(:event_role_assignment, event: event, user: leaver, role: "safeguarding_lead")

      delete admin_series_member_path(series, membership)

      expect(leaver.event_role_assignments.reload).to contain_exactly(elsewhere, by_hand)
      expect(key_works?(elsewhere.event, elsewhere_key.token)).to be(true)
      expect(flash[:notice]).to include("still have another staff role on Maple Meetup")
    end
  end

  describe "creating an event with a series key whose issuer has left the series" do
    it "creates the event without making them an admin on it" do
      membership = create(:series_role_assignment, :owner, event_series: series)
      key = SeriesApiToken.generate_for(series, user: membership.user, name: "series-ops").token
      # As it sat before removing a member revoked their keys.
      membership.destroy!

      post "/api/v1/series/#{series.slug}/events",
        params: { event: { name: "Maple Meetup", support_email: "maple@events.hackclub.com" } },
        headers: { "Authorization" => "Bearer #{key}" }

      expect(response).to have_http_status(:created)
      expect(Event.find_by!(name: "Maple Meetup").event_role_assignments).to be_empty
    end
  end
end
