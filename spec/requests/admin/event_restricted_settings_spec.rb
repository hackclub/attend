require "rails_helper"

# Settings with a page or button of their own that some roles are refused:
# the event form and the setup wizard accept them too, and hold them to the
# same bar.
RSpec.describe "Restricted settings on the event forms", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:event) do
    create(:event, onboarding_invites_held: true, guardian_invites_locked: true, freedom_waivers_enabled: true)
  end
  let(:changes) do
    { onboarding_invites_held: "0", guardian_invites_locked: "0", freedom_waivers_enabled: "0", github_linking: "required",
      itch_linking: "required", github_help_url: "https://example.com/help", itch_help_url: "https://example.com/help", groups_enabled: "1" }
  end

  def sign_in_with_role(role)
    sign_in create(:event_role_assignment, event: event, user: create(:user), role: role).user
  end

  def save_everywhere
    patch admin_event_path(event), params: { event: changes }
    patch admin_event_setup_modules_path(event), params: { event: changes }
    event.reload
  end

  def field_names
    Nokogiri::HTML5(response.body).css("input[name]").map { |input| input["name"] }.uniq
  end

  %w[limited safeguarding_lead].each do |role|
    it "leaves waivers, account linking and invitation holds alone for #{role} staff" do
      sign_in_with_role(role)

      expect { save_everywhere }.not_to have_enqueued_job(SendHeldOnboardingInvitesJob)
      expect(event).to have_attributes(onboarding_invites_held?: true, guardian_invites_locked?: true,
        freedom_waivers_enabled?: true, linked_account_providers: [], groups_enabled?: true)
      expect(event.account_help_url("github")).to be_nil
      expect(SendPendingGuardianInvitesJob).not_to have_been_enqueued

      get admin_event_setup_modules_path(event)
      expect(field_names).to include("event[groups_enabled]")
      expect(field_names).not_to include("event[onboarding_invites_held]", "event[guardian_invites_locked]", "event[freedom_waivers_enabled]")
      get features_admin_event_path(event)
      expect(field_names).not_to include("event[onboarding_invites_held]")
    end
  end

  it "lets ops change waivers and account linking but not release invitations" do
    sign_in_with_role("ops")

    expect { save_everywhere }.not_to have_enqueued_job(SendHeldOnboardingInvitesJob)
    expect(event).to have_attributes(onboarding_invites_held?: true, guardian_invites_locked?: false,
      freedom_waivers_enabled?: false, linked_account_providers: %w[github itch])

    get admin_event_setup_modules_path(event)
    expect(field_names).to include("event[guardian_invites_locked]", "event[freedom_waivers_enabled]")
    expect(field_names).not_to include("event[onboarding_invites_held]")
  end

  it "lets event admins change all of them" do
    sign_in_with_role("event_admin")

    get admin_event_setup_modules_path(event)
    expect(field_names).to include("event[onboarding_invites_held]", "event[guardian_invites_locked]", "event[freedom_waivers_enabled]")
    expect { save_everywhere }.to have_enqueued_job(SendHeldOnboardingInvitesJob)
    expect(event).to have_attributes(onboarding_invites_held?: false, guardian_invites_locked?: false)
  end
end
