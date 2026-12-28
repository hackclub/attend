require "rails_helper"

RSpec.describe Reader do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event) }
  let(:admin) { create(:user, global_role: "global_admin") }
  let(:reader) { create(:reader, event: event, operator: admin) }

  describe "its token" do
    it "is found by its value, stored only as a digest, and replaced by a new one" do
      first = reader.issue_token!

      expect(first).to start_with(Reader::TOKEN_PREFIX)
      expect(reader.reload.token_digest).to eq(Digest::SHA256.hexdigest(first))
      expect(described_class.find_by_token(first)).to eq(reader)

      second = reader.issue_token!
      expect(described_class.find_by_token(first)).to be_nil
      expect(described_class.find_by_token(second)).to eq(reader)
    end

    it "stops working the moment the reader is unpaired" do
      token = reader.issue_token!
      reader.revoke!(by: admin)

      expect(described_class.find_by_token(token)).to be_nil
      expect(reader.revoked_by).to eq(admin)
    end
  end

  describe "#suspension_reason" do
    it "is nil while the operator can change the event" do
      expect(reader).not_to be_suspended
    end

    it "names nobody when the operator has lost their place or their account" do
      ops = create(:event_role_assignment, event: event, role: "ops")
      reader.update!(operator: ops.user)
      expect(reader).not_to be_suspended

      ops.destroy!
      expect(reader.reload.suspension_reason).to include(event.name)
      expect(reader.suspension_reason).not_to include(ops.user.name)

      reader.update!(operator: nil)
      expect(reader.suspension_reason).to include("no longer has an Attend account")
    end
  end

  describe "#update_by settings" do
    it "casts what a form or JSON sends, and clears a key sent empty" do
      expect(reader.update_by(admin, settings: { "brightness" => "8000", "beep" => "0", "offline" => "reject", "result_seconds" => "2.5" })).to be(true)
      expect(reader.reload.settings).to eq("brightness" => 8000, "beep" => false, "offline" => "reject", "result_seconds" => 2.5)

      expect(reader.update_by(admin, settings: { "brightness" => "", "beep" => nil })).to be(true)
      expect(reader.reload.settings).to eq("offline" => "reject", "result_seconds" => 2.5)
    end

    it "refuses a value out of range and a key it doesn't know, changing nothing" do
      expect(reader.update_by(admin, settings: { "brightness" => 10_001 })).to be(false)
      expect(reader.errors.full_messages.to_sentence).to include("Brightness")

      expect(reader.update_by(admin, settings: { "volume" => 3 })).to be(false)
      expect(reader.errors.full_messages.to_sentence).to include("volume is not a reader setting")
      expect(reader.reload.settings).to eq({})
    end

    it "lets only a safeguarding lead or a global admin switch the freedom waiver on, and anyone switch it off" do
      ops = create(:event_role_assignment, event: event, role: "ops").user
      lead = create(:event_role_assignment, event: event, role: "safeguarding_lead").user

      expect(reader.update_by(ops, settings: { "show_freedom_waiver" => true })).to be(false)
      expect(reader.reload.settings["show_freedom_waiver"]).to be_nil

      expect(reader.update_by(lead, settings: { "show_freedom_waiver" => true })).to be(true)
      # Left on, an ops volunteer can still change something else...
      expect(reader.update_by(ops, name: "Side door")).to be(true)
      expect(reader.reload.settings["show_freedom_waiver"]).to be(true)
      # ...and switch it off.
      expect(reader.update_by(ops, settings: { "show_freedom_waiver" => false })).to be(true)
      expect(reader.reload.settings["show_freedom_waiver"]).to be(false)
    end
  end

  describe "#device_settings" do
    it "says what will really be shown, whatever is stored" do
      reader.update!(settings: { "show_freedom_waiver" => true, "brightness" => 500 })
      allow(event).to receive_messages(groups_enabled?: false, freedom_waivers_enabled?: false)

      expect(reader.device_settings).to eq("brightness" => 500, "show_group" => false, "show_freedom_waiver" => false)

      allow(event).to receive_messages(groups_enabled?: true, freedom_waivers_enabled?: true)
      expect(reader.device_settings).to eq("brightness" => 500, "show_group" => true, "show_freedom_waiver" => true)
    end
  end

  it "won't take a scan point from another event" do
    other = create(:event).scan_contexts.find_by!(checks_in: true)

    expect(reader.update_by(admin, scan_context_id: other.id)).to be(false)
    expect(reader.reload.scan_context.event).to eq(event)
  end

  it "counts as online for a minute after it last reported" do
    reader.record_heartbeat!(firmware_version: "1.4.2", queued_scans: 3, nfc: "ready", uptime_seconds: 60)
    expect(reader).to be_online
    expect(reader).to be_queued_scans

    travel_to(2.minutes.from_now) { expect(reader).not_to be_online }
  end

  describe ".visible_events_for" do
    let(:own) { create(:event) }
    let(:series_event) { create(:event, event_series: create(:event_series)) }
    let!(:unrelated) { create(:event) }

    it "is every event a person can open, read-only ones included, and no other" do
      user = create(:user)
      create(:event_role_assignment, user: user, event: own, role: "read_only")
      create(:series_role_assignment, user: user, event_series: series_event.event_series)

      visible = described_class.visible_events_for(user)

      expect(visible).to contain_exactly(own, series_event)
      expect(Event.all.select { |event| user.can_access_event?(event) }).to match_array(visible)
      # Narrower: what they could pair a reader to.
      expect(described_class.manageable_events_for(user)).to contain_exactly(series_event)
    end

    it "is every event for global admins and global read-only staff, and none for nobody" do
      expect(described_class.visible_events_for(create(:user, global_role: "global_admin"))).to include(own, unrelated)
      expect(described_class.visible_events_for(create(:user, global_role: "read_only"))).to include(own, unrelated)
      expect(described_class.visible_events_for(create(:user))).to be_empty
      expect(described_class.visible_events_for(nil)).to be_empty
    end
  end
end
