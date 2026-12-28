require "rails_helper"

# The start date decides who is a minor at the event, so only event admins,
# ops, series members and global admins may move an existing event's dates.
RSpec.describe "Who may change an event's dates", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, starts_at: Time.utc(2027, 3, 1, 9), ends_at: Time.utc(2027, 3, 3, 17), timezone: "UTC") }

  def sign_in_with_role(role)
    create(:event_role_assignment, event: event, user: create(:user), role: role).user.tap { |user| sign_in user }
  end

  def dates
    event.reload.slice(:starts_at, :ends_at, :timezone)
  end

  let(:moved) { { starts_at: "2027-09-01T09:00", ends_at: "2027-09-03T17:00", timezone: "Pacific/Auckland" } }

  %w[limited safeguarding_lead].each do |role|
    it "keeps the dates as they are for #{role} staff, who can still save other settings" do
      sign_in_with_role(role)

      expect {
        patch admin_event_path(event), params: { event: moved.merge(venue_name: "Fictional Hall") }
        patch admin_event_setup_schedule_path(event), params: { event: moved.merge(location_city: "Exampleton") }
      }.not_to change { dates }
      expect(event).to have_attributes(venue_name: "Fictional Hall", location_city: "Exampleton")

      get edit_admin_event_path(event)
      expect(response.body).not_to include("event[starts_at]", "event[timezone]")
      get admin_event_setup_schedule_path(event)
      expect(response.body).not_to include("event[starts_at]")
      expect(response.body).to include("event[location_city]")
    end
  end

  it "lets ops move them on both pages" do
    sign_in_with_role("ops")

    get edit_admin_event_path(event)
    expect(response.body).to include("event[starts_at]", "event[timezone]")
    patch admin_event_path(event), params: { event: moved }
    expect(event.reload.local_start_date).to eq(Date.new(2027, 9, 1))

    patch admin_event_setup_schedule_path(event), params: { event: { starts_at: "2027-08-01T09:00" } }
    expect(event.reload.local_start_date).to eq(Date.new(2027, 8, 1))
  end
end
