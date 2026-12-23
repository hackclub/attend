require "rails_helper"
require "rake"

RSpec.describe "former_staff:access" do
  before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?("former_staff:access") }

  let(:series) { create(:event_series) }
  let(:event) { create(:event, event_series: series, slug: "maple-meetup") }
  let(:former_owner) { create(:user, email: "former.owner@example.com") }
  let(:owner) { create(:series_role_assignment, :owner, event_series: series).user }
  let!(:left_keys) do
    [ SeriesApiToken.generate_for(series, user: former_owner, name: "old-series"),
      EventApiToken.generate_for(create(:event), user: former_owner, name: "old-event") ]
  end
  let!(:kept_keys) do
    [ SeriesApiToken.generate_for(series, user: owner, name: "current-series"),
      EventApiToken.generate_for(event, user: owner, name: "current-event"),
      EventApiToken.generate_for(event, user: nil, name: "account-gone") ]
  end
  let!(:role) { create(:event_role_assignment, event: event, user: former_owner, role: "event_admin") }

  # Removed the way it worked before removing a member took their access.
  before { create(:series_role_assignment, :owner, event_series: series, user: former_owner).destroy! }

  def run(apply:)
    previous = ENV["APPLY"]
    ENV["APPLY"] = apply ? "1" : nil
    expect { Rake::Task["former_staff:access"].execute }
      .to output(a_string_including("old-series", "old-event", "former.owner@example.com").and(not_including("current-"))).to_stdout
  ensure
    ENV["APPLY"] = previous
  end

  def not_including(text) = satisfy { |output| output.exclude?(text) }

  it "only lists on a dry run" do
    run(apply: false)

    expect(left_keys.each(&:reload)).to all(be_active)
  end

  it "revokes the keys of former staff and leaves roles and other keys alone" do
    run(apply: true)

    expect(left_keys.each(&:reload)).to all(be_revoked)
    expect(kept_keys.each(&:reload)).to all(be_active)
    expect(EventRoleAssignment.exists?(role.id)).to be(true)
  end
end
