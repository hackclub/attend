require "rails_helper"

# Sibling groups hang off participants, not events, so every action has to
# scope them to the event in the URL. Rooming staff on one event must not be
# able to build groups from, rename, or delete another event's groups.
RSpec.describe "Admin::SiblingGroups", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:other_event) { create(:event) }

  let(:user) do
    User.create!(email: "ops-siblings@example.com", name: "Ops").tap do |u|
      EventRoleAssignment.create!(user: u, event: event, role: "ops")
    end
  end

  let(:mine_a) { create(:participant_event, event: event).participant }
  let(:mine_b) { create(:participant_event, event: event).participant }
  let(:theirs_a) { create(:participant_event, event: other_event).participant }
  let(:theirs_b) { create(:participant_event, event: other_event).participant }

  def sibling_group_for(*participants, label: "Group")
    SiblingGroup.create!(label: label).tap do |group|
      participants.each { |p| group.sibling_memberships.create!(participant: p) }
    end
  end

  before { sign_in user }

  describe "POST create" do
    it "creates a group from this event's participants" do
      expect {
        post admin_event_sibling_groups_path(event_slug: event.slug),
          params: { participant_ids: [ mine_a.id, mine_b.id ], label: "Ours" }, as: :json
      }.to change(SiblingGroup, :count).by(1)

      expect(response).to have_http_status(:ok)
      expect(SiblingGroup.last.participants).to contain_exactly(mine_a, mine_b)
    end

    it "rejects participants from another event" do
      expect {
        post admin_event_sibling_groups_path(event_slug: event.slug),
          params: { participant_ids: [ theirs_a.id, theirs_b.id ] }, as: :json
      }.not_to change(SiblingGroup, :count)

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "rejects a mix of this event's and another event's participants" do
      expect {
        post admin_event_sibling_groups_path(event_slug: event.slug),
          params: { participant_ids: [ mine_a.id, theirs_a.id ] }, as: :json
      }.not_to change(SiblingGroup, :count)

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "rejects a repeated id posing as two participants" do
      expect {
        post admin_event_sibling_groups_path(event_slug: event.slug),
          params: { participant_ids: [ mine_a.id, mine_a.id ] }, as: :json
      }.not_to change(SiblingGroup, :count)

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "PATCH update" do
    it "renames this event's group" do
      group = sibling_group_for(mine_a, mine_b)

      patch admin_event_sibling_group_path(event_slug: event.slug, id: group.id),
        params: { label: "Renamed" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(group.reload.label).to eq("Renamed")
    end

    it "refuses another event's group" do
      group = sibling_group_for(theirs_a, theirs_b, label: "Theirs")

      patch admin_event_sibling_group_path(event_slug: event.slug, id: group.id),
        params: { label: "Hijacked" }, as: :json

      expect(response).to have_http_status(:redirect) # app-wide RecordNotFound handling
      expect(group.reload.label).to eq("Theirs")
    end
  end

  describe "DELETE destroy" do
    it "deletes this event's group" do
      group = sibling_group_for(mine_a, mine_b)

      delete admin_event_sibling_group_path(event_slug: event.slug, id: group.id), as: :json

      expect(response).to have_http_status(:ok)
      expect(SiblingGroup.exists?(group.id)).to be(false)
    end

    it "refuses another event's group" do
      group = sibling_group_for(theirs_a, theirs_b)

      delete admin_event_sibling_group_path(event_slug: event.slug, id: group.id), as: :json

      expect(response).to have_http_status(:redirect) # app-wide RecordNotFound handling
      expect(SiblingGroup.exists?(group.id)).to be(true)
    end
  end

  it "refuses rooming changes on an event the user has no role on" do
    post admin_event_sibling_groups_path(event_slug: other_event.slug),
      params: { participant_ids: [ theirs_a.id, theirs_b.id ] }, as: :json

    expect(SiblingGroup.count).to eq(0)
    expect(response).not_to have_http_status(:ok)
  end
end
