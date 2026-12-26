require "rails_helper"

# A live stream follows the subscriber's access: it's checked when the page
# subscribes and again before each delivery, so removing a role takes effect on
# tabs that are already open and on stream names someone kept.
RSpec.describe "Live stream access", type: :channel do
  let(:event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:user) { create(:user) }
  let!(:assignment) { create(:event_role_assignment, user: user, event: event, role: "event_admin") }

  shared_examples "a stream that follows the role" do
    it "delivers while the person has the role, and stops once it's removed" do
      listener = subscribe_as(user)
      expect(listener).to be_confirmed

      listener.broadcast(broadcasting, "before")
      assignment.destroy!
      listener.broadcast(broadcasting, "after")

      expect(listener.received).to eq([ "before" ])
    end

    it "refuses someone without a role" do
      expect(subscribe_as(create(:user))).to be_rejected
    end
  end

  describe EventScansChannel do
    let(:broadcasting) { "event_scans_#{event.id}" }

    def subscribe_as(user) = listen(user, EventScansChannel, event_id: event.id)

    include_examples "a stream that follows the role"

    it "opens to every role that can see participants, and to series members" do
      %w[ops limited safeguarding_lead].each do |role|
        expect(subscribe_as(create(:event_role_assignment, event: event, role: role).user)).to be_confirmed
      end

      series = create(:event_series)
      event.update!(event_series: series)
      member = create(:user)
      SeriesRoleAssignment.create!(user: member, event_series: series, role: "organizer")
      expect(subscribe_as(member)).to be_confirmed
    end

    it "refuses read-only staff, on the event or everywhere" do
      expect(subscribe_as(create(:event_role_assignment, event: event, role: "read_only").user)).to be_rejected
      expect(subscribe_as(create(:user, global_role: "read_only"))).to be_rejected
    end

    it "carries only the name and who scanned" do
      participant_event = create(:participant_event, event: event, status: :complete)
      participant_event.create_medical!(has_anaphylaxis_risk: true)
      scan_context = event.scan_contexts.find_by!(checks_in: true)

      expect {
        Scan.create!(participant_event: participant_event, user: user, scan_context: scan_context, scanned_at: Time.current)
      }.to have_broadcasted_to(broadcasting).with { |data|
        expect(data.keys).to contain_exactly("scan_id", "scanned_at", "scanned_by", "participant")
        expect(data["participant"]).to eq("display_name" => participant_event.participant.display_name)
      }
    end

    it "names whoever scanned by email until they've confirmed their place" do
      volunteer = create(:user, name: "Marigold Vale", email: "marigold@example.com")
      place = create(:event_role_assignment, user: volunteer, event: event, role: "ops", pending_acceptance: true)
      registration = create(:participant_event, event: event, status: :complete)
      scan_context = event.scan_contexts.find_by!(checks_in: true)
      scan = -> { Scan.create!(participant_event: ParticipantEvent.find(registration.id), user: volunteer, scan_context: scan_context, scanned_at: Time.current) }

      expect(&scan).to have_broadcasted_to(broadcasting).with(hash_including(scanned_by: "marigold@example.com"))

      place.update!(pending_acceptance: false)
      expect(&scan).to have_broadcasted_to(broadcasting).with(hash_including(scanned_by: "Marigold Vale"))
    end

    it "rejects an unknown event" do
      expect(listen(user, EventScansChannel, event_id: SecureRandom.uuid)).to be_rejected
    end
  end

  describe SlackSyncChannel do
    let(:broadcasting) { "slack_sync_#{event.id}" }

    def subscribe_as(user) = listen(user, SlackSyncChannel, event_id: event.id)

    include_examples "a stream that follows the role"
  end

  describe ImportBatchChannel do
    let(:import_batch) { ImportBatch.create!(event: event, status: :previewing, total_count: 0, rows_data: []) }
    let(:broadcasting) { "import_batch_#{import_batch.id}" }

    def subscribe_as(user) = listen(user, ImportBatchChannel, import_batch_id: import_batch.id)

    include_examples "a stream that follows the role"

    it "refuses staff who can't open the import pages" do
      assignment.update!(role: "ops")

      expect(subscribe_as(user)).to be_rejected
    end

    it "stops a series organizer's updates once the event moves to another series" do
      assignment.destroy!
      series = create(:event_series)
      event.update!(event_series: series)
      SeriesRoleAssignment.create!(user: user, event_series: series, role: "organizer")
      listener = subscribe_as(user)

      listener.broadcast(broadcasting, "before")
      event.update!(event_series: create(:event_series))
      listener.broadcast(broadcasting, "after")

      expect(listener.received).to eq([ "before" ])
    end
  end

  describe Turbo::StreamsChannel do
    let(:ticket) { Ticket.create!(channel: "whatsapp", phone_number: "+14155550122", status: "open", event: event) }

    def stream_name(*streamables) = Turbo::StreamsChannel.send(:stream_name_from, streamables)

    def listen_to(user, *streamables)
      listen(user, Turbo::StreamsChannel, signed_stream_name: Turbo::StreamsChannel.signed_stream_name(streamables))
    end

    describe "a ticket's messages" do
      let(:broadcasting) { stream_name(ticket, :messages) }

      def subscribe_as(user) = listen_to(user, ticket, :messages)

      include_examples "a stream that follows the role"

      it "stops when the ticket moves to an event the person doesn't staff" do
        listener = subscribe_as(user)
        ticket.update!(event: create(:event))
        listener.broadcast(broadcasting, "after")

        expect(listener).to be_confirmed
        expect(listener.received).to be_empty
      end

      it "stays open to global admins" do
        expect(subscribe_as(create(:user, global_role: "global_admin"))).to be_confirmed
      end
    end

    describe "a person's own notifications" do
      let(:broadcasting) { "user_#{user.id}_notifications" }

      def subscribe_as(user) = listen_to(user, broadcasting)

      include_examples "a stream that follows the role"

      it "refuses anyone else, whatever they staff" do
        colleague = create(:event_role_assignment, event: event, role: "event_admin").user

        expect(subscribe_as(colleague)).to be_rejected
      end
    end

    # The inbox has SupportInboxChannel now. These two streams used to carry
    # every event's rows, and a page opened before the change may still ask.
    it "refuses the retired streams that carried every event's tickets" do
      admin = create(:user, global_role: "global_admin")

      expect(listen_to(admin, :tickets_index)).to be_rejected
      expect(listen_to(admin, :tickets_notifications)).to be_rejected
    end

    it "refuses a stream it has no rule for" do
      expect(listen_to(create(:user, global_role: "global_admin"), :something_else)).to be_rejected
    end

    it "refuses a name Attend didn't sign" do
      expect(listen(user, Turbo::StreamsChannel, signed_stream_name: "user_#{user.id}_notifications")).to be_rejected
    end
  end
end
