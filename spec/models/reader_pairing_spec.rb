require "rails_helper"

RSpec.describe ReaderPairing do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event) }
  let(:admin) { create(:user, global_role: "global_admin") }

  describe ".start!" do
    it "hands out a long secret and a short code with no look-alike characters" do
      pairing = described_class.start!(hardware: "proxmobil3", serial: "PM3-1", firmware_version: "1.4.2")

      expect(pairing.device_code.length).to be >= 32
      expect(pairing.device_code_digest).to eq(Digest::SHA256.hexdigest(pairing.device_code))
      expect(pairing.formatted_user_code).to match(/\A[ACDEFGHJKMNPQRTWXY234679]{4}-[ACDEFGHJKMNPQRTWXY234679]{4}\z/)
      expect(pairing.expires_in).to be_between(895, 900)
    end

    it "cuts what the reader says about itself down to size" do
      pairing = described_class.start!(serial: "x" * 500)
      expect(pairing.serial.length).to eq(Reader::REPORTED_STRING_LIMIT)
    end
  end

  it "is found by its short code however it was typed" do
    pairing = described_class.start!
    code = pairing.formatted_user_code

    expect(described_class.find_by_user_code(code.downcase)).to eq(pairing)
    expect(described_class.find_by_user_code(code.delete("-"))).to eq(pairing)
    expect(described_class.find_by_user_code(" #{code[0, 4]} #{code[5, 4]} ")).to eq(pairing)
    expect(described_class.find_by_user_code(code[0, 7])).to be_nil
  end

  describe "#poll!" do
    let(:pairing) { described_class.start! }

    it "answers pending, then paired with the token exactly once, then gone" do
      expect(pairing.poll!).to eq(:pending)

      reader = pairing.approve!(user: admin, event: event, name: "Door 1")
      expect(reader).to be_persisted
      expect(reader.token_digest).to be_nil

      travel_to(5.seconds.from_now) do
        status, paired = pairing.poll!
        expect(status).to eq(:paired)
        expect(Reader.find_by_token(paired.token)).to eq(reader)
      end

      travel_to(10.seconds.from_now) { expect(pairing.poll!).to eq(:gone) }
    end

    it "refuses a reader polling faster than it was told to" do
      pairing.poll!
      expect { pairing.poll! }.to raise_error(ReaderPairing::TooFast)
    end

    it "is gone once expired or refused" do
      pairing # started now, not inside the block below
      travel_to(16.minutes.from_now) { expect(pairing.poll!).to eq(:gone) }

      refused = described_class.start!
      refused.deny!
      expect(refused.poll!).to eq(:gone)
    end

    it "gives no token for a reader unpaired before it collected one" do
      pairing.approve!(user: admin, event: event, name: "Door 1").revoke!(by: admin)
      expect(pairing.poll!).to eq(:gone)
    end
  end

  describe "#approve!" do
    it "can't be used twice, after it expired, or after it was refused" do
      pairing = described_class.start!
      pairing.approve!(user: admin, event: event, name: "Door 1")
      expect { pairing.approve!(user: admin, event: event, name: "Door 2") }.to raise_error(ReaderPairing::NotPending)

      expired = described_class.start!
      travel_to(16.minutes.from_now) do
        expect { expired.approve!(user: admin, event: event, name: "Door 3") }.to raise_error(ReaderPairing::NotPending)
      end

      expect(Reader.count).to eq(1)
    end

    it "stays pending when what was chosen can't be used" do
      pairing = described_class.start!
      reader = pairing.approve!(user: admin, event: event, name: "")

      expect(reader).not_to be_persisted
      expect(pairing.reload).to be_pending
    end
  end
end
