require "rails_helper"

RSpec.describe SlackBlastRecipient, type: :model do
  it "starts out pending" do
    expect(create(:slack_blast_recipient)).to be_pending
  end

  it "reaches its participant through the registration" do
    participant_event = create(:participant_event)
    recipient = build(:slack_blast_recipient, participant_event: participant_event)

    expect(recipient.participant).to eq(participant_event.participant)
  end

  it "goes when its blast is deleted" do
    recipient = create(:slack_blast_recipient)

    expect { recipient.slack_blast.destroy! }.to change(described_class, :count).by(-1)
  end
end
