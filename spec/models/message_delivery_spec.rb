require "rails_helper"

RSpec.describe MessageDelivery do
  describe "#recipient_name" do
    it "falls back to a guardian's full name" do
      delivery = described_class.new(
        guardian: build(:guardian, legal_first_name: "Jane", legal_last_name: "Guardian"),
        channel: "email",
        recipient_email: "guardian@example.com"
      )

      expect(delivery.recipient_name).to eq("Jane Guardian")
    end

    it "prefers a participant's display name" do
      delivery = described_class.new(
        participant_event: build(:participant_event, participant: build(:participant, preferred_name: "Johnny")),
        channel: "email",
        recipient_email: "participant@example.com"
      )

      expect(delivery.recipient_name).to eq("Johnny")
    end

    it "falls back to the recipient email when there is no recipient record" do
      delivery = described_class.new(channel: "email", recipient_email: "nobody@example.com")

      expect(delivery.recipient_name).to eq("nobody@example.com")
    end
  end

  describe "#recipient_identifier" do
    it "names the app account a push goes to" do
      user = build(:user, email: "app-user@example.com")
      delivery = described_class.new(
        participant_event: build(:participant_event, participant: build(:participant, user: user)),
        channel: "push"
      )

      expect(delivery.recipient_identifier).to eq("app-user@example.com")
    end

    it "falls back to a generic label for a push without an account" do
      delivery = described_class.new(participant_event: build(:participant_event), channel: "push")

      expect(delivery.recipient_identifier).to eq("App")
    end

    it "uses the channel's address otherwise" do
      delivery = described_class.new(channel: "sms", recipient_phone: "+12025550100", recipient_email: "x@example.com")

      expect(delivery.recipient_identifier).to eq("+12025550100")
    end
  end

  describe "#catch_up?" do
    it "comes from the column, defaulting to false" do
      expect(described_class.new).not_to be_catch_up
      expect(described_class.new(catch_up: true)).to be_catch_up
    end
  end

  describe "#recipient_identifier_for" do
    let(:guardian) { create(:guardian, email: "made-up-guardian@example.com") }

    it "withholds every guardian channel without PII access" do
      %w[email sms slack].each do |channel|
        delivery = described_class.new(guardian: guardian, channel: channel, recipient_email: guardian.email,
          recipient_phone: "+12025550100", recipient_slack_id: "U123")

        expect(delivery).to be_contact_restricted
        expect(delivery.recipient_identifier_for(show_pii: false)).to be_nil
        expect(delivery.recipient_identifier_for(show_pii: true)).to be_present
      end
    end

    it "withholds an attendee's phone number but not their email" do
      participant_event = build(:participant_event)
      sms = described_class.new(participant_event: participant_event, channel: "sms", recipient_phone: "+12025550100")
      email = described_class.new(participant_event: participant_event, channel: "email", recipient_email: "p@example.com")

      expect(sms.recipient_identifier_for(show_pii: false)).to be_nil
      expect(email.recipient_identifier_for(show_pii: false)).to eq("p@example.com")
    end
  end

  describe "#error_message_for" do
    it "scrubs a restricted recipient's details out of the error" do
      guardian = create(:guardian, email: "made-up-guardian@example.com")
      delivery = described_class.new(guardian: guardian, channel: "email", recipient_email: guardian.email,
        error_message: "Address made-up-guardian@example.com is inactive")

      expect(delivery.error_message_for(show_pii: false)).to eq("Address [hidden] is inactive")
      expect(delivery.error_message_for(show_pii: true)).to eq("Address made-up-guardian@example.com is inactive")
    end
  end
end
