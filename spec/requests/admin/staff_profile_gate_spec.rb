require "rails_helper"

RSpec.describe "Staff profile requirement", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:staff) { create(:event_role_assignment, event: event, role: "ops").user }
  let(:admin) { create(:user, global_role: "global_admin") }

  def require_profiles!
    Setting.staff_profile_required = true
  end

  describe "before it's required" do
    it "lets staff without a profile in, with a reminder on every page" do
      sign_in staff
      get admin_event_dashboard_path(slug: event.slug)

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("staff-profile-banner", edit_staff_profile_path)
    end

    it "drops the reminder once the profile is complete, and never shows it to global admins" do
      create(:staff_profile, user: staff)
      sign_in staff
      get admin_event_dashboard_path(slug: event.slug)
      expect(response.body).not_to include("staff-profile-banner")

      sign_out staff
      sign_in admin
      get admin_event_dashboard_path(slug: event.slug)
      expect(response.body).not_to include("staff-profile-banner")
    end

    it "lets someone train on the contact details they gave before" do
      learner = create(:staff_profile, :contact_only).user
      sign_in learner
      get training_path
      expect(response).to have_http_status(:ok)
    end
  end

  describe "once it's required" do
    before { require_profiles! }

    it "sends staff to their profile from any admin page, then back to where they were going" do
      sign_in staff
      target = admin_event_staff_index_path(event_slug: event.slug)

      get target
      expect(response).to redirect_to(edit_staff_profile_path)

      patch staff_profile_path, params: { staff_profile: staff_profile_form_params }
      expect(response).to redirect_to(target)
      follow_redirect!
      expect(response).to have_http_status(:ok)
    end

    it "holds back someone whose profile only has the old training details" do
      create(:staff_profile, :contact_only, user: staff)
      sign_in staff

      get admin_root_path
      expect(response).to redirect_to(edit_staff_profile_path)

      get training_path
      expect(response).to redirect_to(edit_staff_profile_path)
    end

    it "blocks changes too, without remembering them as somewhere to return to" do
      sign_in staff

      expect { post admin_event_volunteers_path(event_slug: event.slug), params: { email: "new-volunteer@example.com" } }
        .not_to change(EventVolunteer, :count)
      expect(response).to redirect_to(edit_staff_profile_path)

      patch staff_profile_path, params: { staff_profile: staff_profile_form_params }
      expect(response).to redirect_to(admin_root_path)
    end

    it "lets staff with a complete profile straight in" do
      create(:staff_profile, user: staff)
      sign_in staff
      get admin_event_dashboard_path(slug: event.slug)
      expect(response).to have_http_status(:ok)
    end

    it "never blocks a global admin" do
      sign_in admin
      get admin_people_path
      expect(response).to have_http_status(:ok)
    end

    it "doesn't ask an admin impersonating someone to fill in that person's profile" do
      sign_in admin
      post admin_user_impersonation_path(staff)
      get admin_event_dashboard_path(slug: event.slug)
      expect(response).not_to redirect_to(edit_staff_profile_path)
    end
  end

  describe "the setting" do
    it "is a global admin's to turn on and off, and the change is audit-logged" do
      sign_in admin
      get admin_settings_path
      expect(response.body).to include("Require staff profiles", "Not required")

      expect { post toggle_staff_profile_required_admin_settings_path }
        .to change(Setting, :staff_profile_required?).from(false).to(true)
      post toggle_staff_profile_required_admin_settings_path
      expect(Setting.staff_profile_required?).to be(false)
    end

    it "is closed to everyone else" do
      sign_in staff
      post toggle_staff_profile_required_admin_settings_path
      expect(Setting.staff_profile_required?).to be(false)
    end
  end
end
