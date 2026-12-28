require "rails_helper"
require "rake"

RSpec.describe "backfill:participant_emails" do
  before(:all) do
    Rails.application.load_tasks unless Rake::Task.task_defined?("backfill:participant_emails")
  end

  let(:participant) do
    create(:participant, email: "typed.in@example.com", user: create(:user, email: "account@example.com"))
  end
  let(:invitation) do
    event = create(:participant_event, participant: participant).event
    create(:invitation, event: event, email: "typed.in@example.com")
  end

  before { invitation }

  def run_task(apply: nil)
    original = ENV["APPLY"]
    ENV["APPLY"] = apply
    Rake::Task["backfill:participant_emails"].reenable
    expect { Rake::Task["backfill:participant_emails"].invoke }.to output.to_stdout
  ensure
    ENV["APPLY"] = original
  end

  it "puts the account's email back without moving invitations sent to the old one" do
    run_task(apply: "1")

    expect(participant.reload.email).to eq("account@example.com")
    expect(invitation.reload.email).to eq("typed.in@example.com")
  end

  it "writes nothing on a dry run" do
    run_task

    expect(participant.reload.email).to eq("typed.in@example.com")
  end
end
