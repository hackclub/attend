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

  %i[ops limited safeguarding_lead read_only].each do |role|
    it "refuses #{role} staff, who can't open the import pages either" do
      subscribe_as(role)

      expect(subscription).to be_rejected
    end
  end
end
