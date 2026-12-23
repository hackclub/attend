require "rails_helper"
require "rake"

RSpec.describe "guardian_phones:backfill_confirmations" do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("guardian_phones:backfill_confirmations")
  end

  def run(apply:)
    task = Rake::Task["guardian_phones:backfill_confirmations"]
    task.reenable
    stub_const("ENV", ENV.to_h.merge("APPLY" => apply))
    expect { task.invoke }.to output(/1 guardian phone number/).to_stdout
  end

  it "confirms only guardians who used their link, at one event, with a number of their own" do
    used = create(:guardian_participant_event, accepted_at: 1.day.ago)
    unused = create(:guardian_participant_event)
    shared = create(:guardian_participant_event, accepted_at: 1.day.ago)
    create(:guardian_participant_event, guardian: shared.guardian)
    same_number = create(:guardian_participant_event, accepted_at: 1.day.ago)
    same_number.participant_event.participant.update_columns(phone: same_number.guardian.phone)

    run(apply: "0")
    expect(used.reload.phone_confirmed_at).to be_nil

    run(apply: "1")
    expect(used.reload.phone_confirmed_at).to be_present
    expect([ unused, shared, same_number ].map { |link| link.reload.phone_confirmed_at }).to all(be_nil)
  end
end
