require "rails_helper"

RSpec.describe "Admin participant safeguarding permissions", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:user) { create(:user) }
  let(:own_registration) do
    create(:participant_event, event: event, participant: create(:participant, user: user))
  end
  let(:other_registration) { create(:participant_event, event: event) }
  let(:guardian_permissions) do
    { freedom_waiver_granted: true, can_leave_unaccompanied: true, authorized_pickup_adults: "Changed pickup adult" }
  end

  def patch_safeguarding(registration)
    patch safeguarding_admin_event_participant_path(event, registration), params: { safeguarding_info: guardian_permissions }
  end

  shared_examples "staff safeguarding permissions" do
    before { sign_in user }

    it "refuses changes to their own minor's departure and pickup permissions" do
      safeguarding = own_registration.create_safeguarding_info!(
        freedom_waiver_granted: false, can_leave_unaccompanied: false, authorized_pickup_adults: "Guardian-approved adult")

      patch_safeguarding(own_registration)

      expect(flash[:alert]).to eq("You are not authorized to perform this action.")
      expect(safeguarding.reload).to have_attributes(
        freedom_waiver_granted: false, can_leave_unaccompanied: false, authorized_pickup_adults: "Guardian-approved adult")
    end

    it "does not create a safeguarding record for their own registration" do
      own_registration

      expect { patch_safeguarding(own_registration) }.not_to change(SafeguardingInfo, :count)

      expect(flash[:alert]).to eq("You are not authorized to perform this action.")
      expect(own_registration.reload.safeguarding_info).to be_nil
    end

    it "still lets them update another minor's permissions" do
      safeguarding = other_registration.create_safeguarding_info!(freedom_waiver_granted: false, can_leave_unaccompanied: false)

      patch_safeguarding(other_registration)

      expect(response).to redirect_to(admin_event_participant_path(event, other_registration))
      expect(safeguarding.reload).to have_attributes(guardian_permissions)
    end
  end

  %w[event_admin safeguarding_lead].each do |role|
    context "as #{role} staff" do
      before { create(:event_role_assignment, user: user, event: event, role: role) }

      include_examples "staff safeguarding permissions"
    end
  end

  context "as a series member" do
    before do
      event.update!(event_series: create(:event_series))
      create(:series_role_assignment, user: user, event_series: event.event_series)
    end

    include_examples "staff safeguarding permissions"
  end

  it "preserves global admins' ability to change their own safeguarding record" do
    user.update!(global_role: "global_admin")
    sign_in user

    patch_safeguarding(own_registration)

    expect(response).to redirect_to(admin_event_participant_path(event, own_registration))
    expect(own_registration.reload.safeguarding_info).to have_attributes(guardian_permissions)
  end
end
