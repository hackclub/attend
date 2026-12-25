require "rails_helper"

RSpec.describe ImportBatchChannel, type: :channel do
  let(:event) { create(:event) }
  let(:user) { create(:user) }
  let(:import_batch) { ImportBatch.create!(event: event, status: :importing, total_count: 1) }

  def subscribe_as(role)
    create(:event_role_assignment, event: event, user: user, role: role)
    stub_connection current_user: user
    subscribe(import_batch_id: import_batch.id)
  end

  it "streams an import's progress to the event's admins" do
    subscribe_as(:event_admin)

    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_from("import_batch_#{import_batch.id}")
  end

  it "sends the import's current state when the page asks, in case it missed an update" do
    subscribe_as(:event_admin)
    import_batch.update!(status: :completed, imported_count: 1)

    perform :refresh

    expect(transmissions.last).to include("completed" => true, "imported_count" => 1)
  end

  it "sends nothing on refresh once the person's access is gone" do
    subscribe_as(:event_admin)
    EventRoleAssignment.where(user: user).destroy_all

    perform :refresh

    expect(transmissions).to be_empty
  end

  it "sends nothing on refresh once the event moves to a series the person isn't in" do
    series = create(:event_series)
    event.update!(event_series: series)
    create(:series_role_assignment, event_series: series, user: user, role: :organizer)
    stub_connection current_user: user
    subscribe(import_batch_id: import_batch.id)
    expect(subscription).to be_confirmed

    event.update!(event_series: create(:event_series))
    perform :refresh

    expect(transmissions).to be_empty
  end

  it "sends nothing on refresh if the import was cancelled meanwhile" do
    subscribe_as(:event_admin)
    import_batch.destroy!

    expect { perform :refresh }.not_to raise_error
    expect(transmissions).to be_empty
  end

  %i[ops limited safeguarding_lead read_only].each do |role|
    it "refuses #{role} staff, who can't open the import pages either" do
      subscribe_as(role)

      expect(subscription).to be_rejected
    end
  end
end
