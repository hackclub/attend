require "rails_helper"

# A guardian has one record for every event their children go to, so its
# versions say what they gave the others. The History tab holds them to the rule
# for changing that record.
RSpec.describe "A shared guardian on a participant's History tab", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:other_event) { create(:event) }
  let(:participant_event) { create(:participant_event, event: event) }
  let(:guardian) { create(:guardian, city: "Oldtown") }
  let(:notice) { "also linked to a registration at another event" }

  before do
    create(:guardian_participant_event, guardian: guardian, participant_event: participant_event)
    guardian.update!(city: "Newtown")
  end

  def share_guardian
    create(:guardian_participant_event, guardian: guardian, participant_event: create(:participant_event, event: other_event))
  end

  def staff(role) = create(:event_role_assignment, event: event, role: role).user

  def open_history(user)
    sign_in user
    get history_admin_event_participant_path(event_slug: event.slug, id: participant_event.id)
    expect(response).to have_http_status(:ok)
    # The rest of the page is there either way.
    expect(response.body).to include("Participant Event")
  end

  it "leaves the guardian's changes out for staff of this event only, and says so" do
    share_guardian

    %w[event_admin ops safeguarding_lead].each do |role|
      open_history staff(role)

      expect(response.body).not_to include("Oldtown")
      expect(response.body).not_to include("Newtown")
      expect(response.body).to include(notice)
    end
  end

  it "shows them to someone who administers the other event too, and to global admins" do
    share_guardian
    both = staff("event_admin")
    create(:event_role_assignment, user: both, event: other_event, role: "event_admin")

    [ both, create(:user, global_role: "global_admin") ].each do |user|
      open_history user

      expect(response.body).to include("Oldtown", "Newtown")
      expect(response.body).not_to include(notice)
    end
  end

  it "shows them for a guardian no other event shares" do
    open_history staff("ops")

    expect(response.body).to include("Oldtown", "Newtown")
    expect(response.body).not_to include(notice)
  end
end
