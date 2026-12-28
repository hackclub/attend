require "rails_helper"

# The "Pause all email" switch on an event's Features tab and on its series,
# and the warnings staff see while it's on.
RSpec.describe "Pausing email from admin", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:series) { create(:event_series, name: "Hushed Series") }
  let(:event) { create(:event, name: "Hushed Camp", event_series: series) }
  let(:admin) { User.create!(email: "ga-paused@example.com", name: "Global Admin", global_role: "global_admin") }

  before do
    sign_in admin
    get select_admin_event_path(slug: event.slug)
  end

  it "pauses and unpauses an event from the Features tab" do
    get features_admin_event_path(event)
    expect(response.body).to include("Pause all email")

    patch admin_event_path(event), params: { tab: "features", event: { emails_paused: "1" } }
    expect(event.reload).to be_emails_paused

    patch admin_event_path(event), params: { tab: "features", event: { emails_paused: "0" } }
    expect(event.reload).not_to be_emails_paused
  end

  it "pauses every event in a series from the series settings" do
    get edit_admin_series_path(series)
    expect(response.body).to include("Pause all email")

    patch admin_series_path(series), params: { tab: "general", event_series: { emails_paused: "1" } }
    expect(series.reload).to be_emails_paused
    expect(event.reload).to be_emails_paused
  end

  context "as someone who isn't a global admin" do
    let(:event_admin) do
      User.create!(email: "ea-paused@example.com", name: "Event Admin").tap do |user|
        event.event_role_assignments.create!(user: user, role: "event_admin")
      end
    end
    let(:series_owner) do
      User.create!(email: "owner-paused@example.com", name: "Series Owner").tap do |user|
        SeriesRoleAssignment.create!(user: user, event_series: series, role: "owner")
      end
    end

    it "hides the switch from an event admin and ignores it if they send it anyway" do
      sign_in event_admin
      get select_admin_event_path(slug: event.slug)

      get features_admin_event_path(event)
      expect(response.body).not_to include("Pause all email")

      patch admin_event_path(event), params: { tab: "features", event: { emails_paused: "1" } }
      expect(event.reload).not_to be_emails_paused
    end

    it "won't let an event admin unpause what a global admin paused" do
      event.update!(emails_paused: true)
      sign_in event_admin
      get select_admin_event_path(slug: event.slug)

      patch admin_event_path(event), params: { tab: "features", event: { emails_paused: "0" } }
      expect(event.reload).to be_emails_paused
    end

    it "hides the switch from a series owner and ignores it if they send it anyway" do
      sign_in series_owner

      get edit_admin_series_path(series)
      expect(response.body).not_to include("Pause all email")

      patch admin_series_path(series), params: { tab: "general", event_series: { emails_paused: "1" } }
      expect(series.reload).not_to be_emails_paused
    end

    it "still tells them email is paused on the dashboard" do
      event.update!(emails_paused: true)
      sign_in event_admin
      get select_admin_event_path(slug: event.slug)

      get admin_event_dashboard_path(event.slug)
      expect(response.body).to include("Email is paused for this event.")
      expect(response.body).to include("A global admin turned this on")
      expect(response.body).not_to include("Change this in Settings")
    end
  end

  it "warns on the dashboard and the message composer while paused" do
    get admin_event_dashboard_path(event.slug)
    expect(response.body).not_to include("Email is paused for this event.")

    series.update!(emails_paused: true)

    get admin_event_dashboard_path(event.slug)
    expect(response.body).to include("Email is paused for this event.")
    expect(response.body).to include("the Hushed Series series has it paused")

    get new_admin_event_message_path(event)
    expect(response.body).to include("Email copies of this message won't be sent")
  end
end
