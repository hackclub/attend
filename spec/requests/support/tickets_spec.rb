require "rails_helper"

RSpec.describe "Support::Tickets", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:live_event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:other_event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:past_event) { create(:event, starts_at: 4.weeks.ago, ends_at: 2.weeks.ago, registration_open_at: 6.weeks.ago, registration_close_at: 5.weeks.ago) }

  let(:global_admin) { User.create!(email: "ga-tickets@example.com", name: "Global Admin", global_role: "global_admin") }
  let(:event_ops) do
    User.create!(email: "ops-tickets@example.com", name: "Event Ops").tap do |user|
      EventRoleAssignment.create!(user: user, event: live_event, role: "ops")
    end
  end
  let(:past_event_admin) do
    User.create!(email: "past-ea-tickets@example.com", name: "Past Event Admin").tap do |user|
      EventRoleAssignment.create!(user: user, event: past_event, role: "event_admin")
    end
  end
  let(:safeguarding_lead) do
    User.create!(email: "sg-tickets@example.com", name: "Safeguarding Lead").tap do |user|
      EventRoleAssignment.create!(user: user, event: live_event, role: "safeguarding_lead")
    end
  end

  def make_ticket(event: nil, phone: "+14155550111")
    Ticket.create!(channel: "whatsapp", phone_number: phone, status: "open", event: event)
  end

  let!(:pending_ticket) { make_ticket(phone: "+14155550111") }
  let!(:live_ticket) { make_ticket(event: live_event, phone: "+14155550122") }
  let!(:other_ticket) { make_ticket(event: other_event, phone: "+14155550133") }
  let!(:past_ticket) { make_ticket(event: past_event, phone: "+14155550144") }

  describe "GET index" do
    it "shows every ticket to a global admin" do
      sign_in global_admin
      get support_tickets_path

      expect(response).to have_http_status(:ok)
      [ pending_ticket, live_ticket, other_ticket, past_ticket ].each do |ticket|
        expect(response.body).to include(ticket.phone_number)
      end
    end

    it "shows a known sender's unlinked ticket to staff of the sender's events, not the shared queue" do
      make_ticket(phone: "+14155550155").update!(sender_event_ids: [ live_event.id, past_event.id ])
      make_ticket(phone: "+14155550166").update!(sender_event_ids: [ other_event.id ])

      sign_in event_ops
      get support_tickets_path
      expect(response.body).to include("+14155550155")
      expect(response.body).not_to include("+14155550166")

      sign_in past_event_admin
      get support_tickets_path
      expect(response.body).to include("+14155550155")
      expect(response.body).not_to include("+14155550166")

      sign_in global_admin
      get support_tickets_path
      expect(response.body).to include("+14155550155", "+14155550166")
    end

    it "shows event staff the queue of senders we can't place and their own event's tickets only" do
      sign_in event_ops
      get support_tickets_path

      expect(response).to have_http_status(:ok)
      expect(response.body).to include(pending_ticket.phone_number)
      expect(response.body).to include(live_ticket.phone_number)
      expect(response.body).not_to include(other_ticket.phone_number)
      expect(response.body).not_to include(past_ticket.phone_number)
    end

    it "hides the pending queue from staff whose event ended more than 7 days ago" do
      sign_in past_event_admin
      get support_tickets_path

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(pending_ticket.phone_number)
      expect(response.body).to include(past_ticket.phone_number)
    end

    it "takes live updates from the inbox channel, which checks each viewer" do
      sign_in event_ops
      get support_tickets_path
      source = Nokogiri::HTML(response.body).at_css("turbo-cable-stream-source[channel=SupportInboxChannel]")
      expect(source["data-rows"]).to eq("true")

      get support_tickets_path, params: { status: "open" }
      source = Nokogiri::HTML(response.body).at_css("turbo-cable-stream-source[channel=SupportInboxChannel]")
      expect(source["data-rows"]).to eq("false")
    end

    it "denies safeguarding leads" do
      sign_in safeguarding_lead
      get support_tickets_path

      expect(response).to redirect_to(root_path)
    end
  end

  describe "GET show" do
    it "lets active event staff open pending and own-event tickets" do
      sign_in event_ops

      get support_ticket_path(pending_ticket)
      expect(response).to have_http_status(:ok)

      get support_ticket_path(live_ticket)
      expect(response).to have_http_status(:ok)
    end

    it "opens a known sender's unlinked ticket only for staff of the sender's events" do
      pending_ticket.update!(sender_event_ids: [ other_event.id ])
      sign_in event_ops
      get support_ticket_path(pending_ticket)
      expect(response).to have_http_status(:redirect)

      pending_ticket.update!(sender_event_ids: [ other_event.id, live_event.id ])
      get support_ticket_path(pending_ticket)
      expect(response).to have_http_status(:ok)
    end

    it "denies event staff tickets linked to other events" do
      sign_in event_ops
      get support_ticket_path(other_ticket)

      expect(response).to have_http_status(:redirect)
    end

    it "denies pending tickets to staff outside their support window" do
      sign_in past_event_admin
      get support_ticket_path(pending_ticket)

      expect(response).to have_http_status(:redirect)
    end
  end

  describe "contacts registered at events the viewer doesn't staff" do
    let(:sibling_here) { person(Participant, "Mika", "Local") }
    let(:sibling_elsewhere) { person(Participant, "Noor", "Faraway") }
    let(:guardian) { person(Guardian, "Pat", "Parentson", phone: pending_ticket.phone_number) }

    def person(model, first, last, phone: nil)
      model.create!(legal_first_name: first, legal_last_name: last, email: "#{first.downcase}@example.com", phone: phone)
    end

    def register(participant, event)
      registration = create(:participant_event, participant: participant, event: event)
      GuardianParticipantEvent.create!(guardian: guardian, participant_event: registration, relationship: "parent")
    end

    before do
      live_event.update!(name: "Example Live Hackathon")
      other_event.update!(name: "Example Other Hackathon")
      register(sibling_elsewhere, other_event)
      pending_ticket.update!(subject: guardian)
    end

    it "hides them on an unlinked ticket, in the inbox and from the name filter" do
      sign_in event_ops

      get support_ticket_path(pending_ticket)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include("Parentson")
      expect(response.body).not_to include("Faraway")
      expect(response.body).not_to include("Example Other Hackathon")

      get support_tickets_path
      expect(response.body).to include(pending_ticket.phone_number)
      expect(response.body).not_to include("Parentson")

      get support_tickets_path, params: { q: "Parentson" }
      expect(response.body).not_to include(pending_ticket.phone_number)
    end

    it "shows the participants at the viewer's own events, with only those registrations" do
      register(sibling_here, live_event)
      register(sibling_here, past_event)
      past_event.update!(name: "Example Past Hackathon")

      sign_in event_ops
      get support_ticket_path(pending_ticket)

      expect(response.body).to include("Parentson", "Local", "Example Live Hackathon")
      expect(response.body).not_to include("Faraway")
      expect(response.body).not_to include("Example Past Hackathon")

      get support_tickets_path
      expect(response.body).to include("Parentson")
    end

    it "shows a global admin everyone" do
      sign_in global_admin
      get support_ticket_path(pending_ticket)

      expect(response.body).to include("Parentson", "Faraway", "Example Other Hackathon")

      get support_tickets_path, params: { q: "Parentson" }
      expect(response.body).to include(pending_ticket.phone_number)
    end
  end

  describe "GET show with older automated texts in the thread" do
    it "leaves out texts about reports to HQ and staff alerts, and shows the rest" do
      add = ->(ticket, body, source) do
        TicketMessage.create!(ticket: ticket, direction: "outbound", channel: "sms", automated: true, body: body,
                              raw_payload: { "source" => source }.compact)
      end
      add.call(live_ticket, "Doors open at nine", "Broadcast message")
      add.call(live_ticket, "Text with no label", nil)
      add.call(live_ticket, "Your report was received", "Incident reports")
      add.call(live_ticket, "New reply on your ticket", "Staff notifications")
      earlier = make_ticket(event: live_event, phone: live_ticket.phone_number)
      add.call(earlier, "An update on your report", "Incident reports")

      sign_in event_ops
      get support_ticket_path(live_ticket)

      expect(response.body).to include("Doors open at nine", "Text with no label")
      expect(response.body).not_to include("Your report was received")
      expect(response.body).not_to include("Incident reports")
      expect(response.body).not_to include("New reply on your ticket")
      expect(response.body).not_to include("An update on your report")
    end
  end

  describe "GET show WhatsApp reply window" do
    it "warns and disables the composer when the 24-hour window has closed" do
      live_ticket.update!(last_inbound_at: 30.hours.ago)
      sign_in global_admin
      get support_ticket_path(live_ticket)

      expect(response.body).to include("WhatsApp reply window closed")
      expect(response.body).to include("disabled=\"disabled\"")
    end

    it "shows the remaining time and leaves the composer usable inside the window" do
      live_ticket.update!(last_inbound_at: 2.hours.ago)
      sign_in global_admin
      get support_ticket_path(live_ticket)

      expect(response.body).to include("Freeform replies accepted for another")
      expect(response.body).not_to include("disabled=\"disabled\"")
    end

    it "does not mention the window on SMS tickets" do
      sms_ticket = Ticket.create!(channel: "sms", phone_number: "+14155550199", status: "open", event: live_event, last_inbound_at: 5.days.ago)
      sign_in global_admin
      get support_ticket_path(sms_ticket)

      expect(response.body).not_to include("WhatsApp reply window closed")
      expect(response.body).not_to include("disabled=\"disabled\"")
    end
  end

  describe "GET index filters" do
    let!(:participant) do
      Participant.create!(legal_first_name: "Ada", legal_last_name: "Lovelace", email: "ada@example.com", phone: "+14155550199")
    end
    let!(:guardian) do
      Guardian.create!(legal_first_name: "Grace", legal_last_name: "Hopper", email: "grace@example.com", phone: "+14155550188")
    end

    before do
      live_ticket.update!(subject: participant, assigned_to: event_ops, channel: "sms")
      other_ticket.update!(subject: guardian, channel: "signal")
    end

    it "filters by the linked contact's name" do
      sign_in global_admin
      get support_tickets_path, params: { q: "lovel" }

      expect(response.body).to include(live_ticket.phone_number)
      expect(response.body).not_to include(other_ticket.phone_number)
    end

    it "matches guardians as well as participants" do
      sign_in global_admin
      get support_tickets_path, params: { q: "Grace Hopper" }

      expect(response.body).to include(other_ticket.phone_number)
      expect(response.body).not_to include(live_ticket.phone_number)
    end

    it "filters by phone number ignoring formatting" do
      sign_in global_admin
      get support_tickets_path, params: { phone: "(415) 555-0122" }

      expect(response.body).to include(live_ticket.phone_number)
      expect(response.body).not_to include(pending_ticket.phone_number)
    end

    it "filters by channel" do
      sign_in global_admin
      get support_tickets_path, params: { channel: "signal" }

      expect(response.body).to include(other_ticket.phone_number)
      expect(response.body).not_to include(live_ticket.phone_number)
    end

    it "filters by assignee" do
      sign_in global_admin
      get support_tickets_path, params: { assignee: event_ops.id }

      expect(response.body).to include(live_ticket.phone_number)
      expect(response.body).not_to include(other_ticket.phone_number)
    end

    it "filters by unassigned tickets" do
      sign_in global_admin
      get support_tickets_path, params: { assignee: "unassigned" }

      expect(response.body).to include(other_ticket.phone_number)
      expect(response.body).not_to include(live_ticket.phone_number)
    end

    it "filters by status" do
      live_ticket.close!(user: global_admin)

      sign_in global_admin
      get support_tickets_path, params: { status: "closed" }

      expect(response.body).to include(live_ticket.phone_number)
      expect(response.body).not_to include(other_ticket.phone_number)
    end

    it "ignores an assignee that is not a valid id" do
      sign_in global_admin
      get support_tickets_path, params: { assignee: "not-a-uuid" }

      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(live_ticket.phone_number)
    end

    it "combines every filter without blowing up" do
      sign_in global_admin
      get support_tickets_path, params: { q: "ada", phone: "555", channel: "sms", assignee: "not-a-uuid", status: "open" }

      expect(response).to have_http_status(:ok)
    end

    it "still scopes filtered results to what the user may see" do
      sign_in event_ops
      get support_tickets_path, params: { channel: "signal" }

      expect(response.body).not_to include(other_ticket.phone_number)
    end
  end

  describe "PATCH bulk_close" do
    it "closes every selected ticket the user may update" do
      sign_in global_admin
      patch bulk_close_support_tickets_path, params: { ticket_ids: [ pending_ticket.id, live_ticket.id ] }

      expect(response).to redirect_to(support_tickets_path)
      expect(pending_ticket.reload).to be_closed
      expect(live_ticket.reload).to be_closed
      expect(flash[:notice]).to eq("Closed 2 tickets.")
    end

    it "skips tickets outside the user's scope" do
      sign_in event_ops
      patch bulk_close_support_tickets_path, params: { ticket_ids: [ live_ticket.id, other_ticket.id ] }

      expect(live_ticket.reload).to be_closed
      expect(other_ticket.reload).to be_open
      expect(flash[:notice]).to eq("Closed 1 ticket.")
    end

    it "denies staff outside their support window" do
      sign_in past_event_admin
      patch bulk_close_support_tickets_path, params: { ticket_ids: [ pending_ticket.id ] }

      expect(pending_ticket.reload).to be_open
    end

    it "tolerates ids that are not valid uuids" do
      sign_in global_admin
      patch bulk_close_support_tickets_path, params: { ticket_ids: [ "", "nope", pending_ticket.id ] }

      expect(pending_ticket.reload).to be_closed
    end

    it "keeps the active filters on the redirect" do
      sign_in global_admin
      patch bulk_close_support_tickets_path, params: { ticket_ids: [ pending_ticket.id ], channel: "whatsapp", status: "open" }

      expect(response).to redirect_to(support_tickets_path(channel: "whatsapp", status: "open"))
    end

    it "audits each closed ticket" do
      sign_in global_admin

      expect {
        patch bulk_close_support_tickets_path, params: { ticket_ids: [ pending_ticket.id, live_ticket.id ] }
      }.to change { AuditLog.where(action: "close", record_type: "Ticket").count }.by(2)
    end
  end

  describe "what's recorded in the audit log" do
    let(:staff) do
      create(:user).tap do |user|
        [ live_event, other_event ].each { |event| EventRoleAssignment.create!(user: user, event: event, role: "ops") }
      end
    end

    before do
      sign_in staff
      # Picks live_event as the event being worked on.
      get admin_event_dashboard_path(live_event.slug)
    end

    it "files work on a ticket under the ticket's event" do
      patch close_support_ticket_path(other_ticket)
      post support_ticket_notes_path(other_ticket), params: { note: { body: "Called back", note_type: "ops" } }

      logs = AuditLog.where(actor: staff, record_type: %w[Ticket Note])
      expect(logs.pluck(:record_type)).to contain_exactly("Ticket", "Note")
      expect(logs.map(&:event)).to all(eq(other_event))
    end

    it "files work on an unlinked ticket under no event" do
      patch close_support_ticket_path(pending_ticket)

      expect(AuditLog.find_by!(actor: staff, record_type: "Ticket").event).to be_nil
    end

    it "files a reply under the ticket's event" do
      allow(Support::SendTicketMessage).to receive(:call) do |ticket:, body:, user:|
        TicketMessage.create!(ticket: ticket, direction: "outbound", channel: "sms", body: body, user: user)
      end

      post support_ticket_messages_path(other_ticket), params: { ticket_message: { body: "See you at the desk" } }

      expect(AuditLog.find_by!(actor: staff, record_type: "TicketMessage").event).to eq(other_event)
    end
  end

  describe "PATCH close" do
    it "lets active event staff close a pending ticket" do
      sign_in event_ops
      patch close_support_ticket_path(pending_ticket)

      expect(pending_ticket.reload).to be_closed
    end

    it "denies staff outside their support window" do
      sign_in past_event_admin
      patch close_support_ticket_path(pending_ticket)

      expect(response).to have_http_status(:redirect)
      expect(pending_ticket.reload).to be_open
    end
  end

  describe "PATCH set_event" do
    it "lets event staff link a pending ticket to their own event" do
      sign_in event_ops
      patch set_event_support_ticket_path(pending_ticket), params: { event_id: live_event.id }

      expect(pending_ticket.reload.event).to eq(live_event)
    end

    it "rejects linking to an event the user does not staff" do
      sign_in event_ops
      patch set_event_support_ticket_path(pending_ticket), params: { event_id: other_event.id }

      expect(response).to redirect_to(support_ticket_path(pending_ticket))
      expect(flash[:alert]).to be_present
      expect(pending_ticket.reload.event).to be_nil
    end

    it "lets a global admin link to any event" do
      sign_in global_admin
      patch set_event_support_ticket_path(pending_ticket), params: { event_id: other_event.id }

      expect(pending_ticket.reload.event).to eq(other_event)
    end
  end

  describe "PATCH set_subject" do
    it "rejects an event the user does not staff" do
      participant = Participant.create!(legal_first_name: "Test", legal_last_name: "Person", email: "tp@example.com", phone: pending_ticket.phone_number)

      sign_in event_ops
      patch set_subject_support_ticket_path(pending_ticket), params: { subject_type: "Participant", subject_id: participant.id, event_id: other_event.id }

      expect(flash[:alert]).to be_present
      expect(pending_ticket.reload.subject_id).to be_nil
    end

    def participant_at(event, phone:, email:)
      Participant.create!(legal_first_name: "Sam", legal_last_name: "Example", email: email, phone: phone).tap do |participant|
        create(:participant_event, participant: participant, event: event)
      end
    end

    it "links a participant or guardian with the ticket's number at the user's event" do
      participant = participant_at(live_event, phone: pending_ticket.phone_number, email: "sam@example.com")
      guardian = Guardian.create!(legal_first_name: "Pat", legal_last_name: "Example", email: "pat@example.com", phone: live_ticket.phone_number)
      GuardianParticipantEvent.create!(guardian: guardian, participant_event: participant.participant_events.sole, relationship: "parent")

      sign_in event_ops
      patch set_subject_support_ticket_path(pending_ticket), params: { subject_type: "Participant", subject_id: participant.id, event_id: live_event.id }
      patch set_subject_support_ticket_path(live_ticket), params: { subject_type: "Guardian", subject_id: guardian.id, event_id: live_event.id }

      expect(pending_ticket.reload).to have_attributes(subject: participant, event: live_event)
      expect(live_ticket.reload.subject).to eq(guardian)
    end

    it "rejects a contact with another number, or one only at someone else's event" do
      other_number = participant_at(live_event, phone: "+14155550177", email: "other-number@example.com")
      elsewhere = participant_at(other_event, phone: pending_ticket.phone_number, email: "elsewhere@example.com")

      sign_in event_ops
      [ other_number, elsewhere ].each do |participant|
        patch set_subject_support_ticket_path(pending_ticket), params: { subject_type: "Participant", subject_id: participant.id }

        expect(flash[:alert]).to be_present
        expect(pending_ticket.reload.subject_id).to be_nil
      end
    end

    it "rejects a type that isn't a contact" do
      sign_in event_ops
      patch set_subject_support_ticket_path(pending_ticket), params: { subject_type: "User", subject_id: event_ops.id }

      expect(flash[:alert]).to be_present
      expect(pending_ticket.reload.subject_type).to be_nil
    end

    it "still lists, opens and closes a ticket that already holds an unknown contact type" do
      pending_ticket.update_columns(subject_type: "Nonsense", subject_id: SecureRandom.uuid)

      sign_in event_ops
      get support_tickets_path
      expect(response.body).to include(pending_ticket.phone_number)
      get support_ticket_path(pending_ticket)
      expect(response).to have_http_status(:ok)
      patch close_support_ticket_path(pending_ticket)
      expect(pending_ticket.reload).to be_closed
    end
  end

  describe "PATCH assign" do
    it "assigns to someone who can open the ticket, and unassigns" do
      sign_in global_admin
      patch assign_support_ticket_path(live_ticket), params: { user_id: event_ops.id }
      expect(live_ticket.reload.assigned_to).to eq(event_ops)

      patch assign_support_ticket_path(live_ticket), params: { user_id: "" }
      expect(live_ticket.reload.assigned_to).to be_nil
    end

    it "refuses someone who can't open the ticket, or doesn't exist" do
      sign_in event_ops
      [ past_event_admin.id, safeguarding_lead.id, SecureRandom.uuid ].each do |user_id|
        patch assign_support_ticket_path(live_ticket), params: { user_id: user_id }

        expect(response).to redirect_to(support_ticket_path(live_ticket))
        expect(flash[:alert]).to be_present
        expect(live_ticket.reload.assigned_to).to be_nil
      end
    end
  end

  describe "PATCH merge" do
    def add_message(ticket, body)
      TicketMessage.create!(ticket: ticket, direction: "inbound", channel: "whatsapp", body: body)
    end

    it "folds another ticket with the same number into the one being viewed" do
      older = make_ticket(event: live_event, phone: live_ticket.phone_number)
      older.close!(user: global_admin)
      add_message(older, "Original question")

      sign_in event_ops
      patch merge_support_ticket_path(live_ticket), params: { source_id: older.id }

      expect(response).to redirect_to(support_ticket_path(live_ticket))
      expect(older.reload.merged_into).to eq(live_ticket)
      expect(live_ticket.ticket_messages.map(&:body)).to include("Original question")
    end

    it "reopens the surviving ticket when the ticket merged in is open" do
      older = make_ticket(event: live_event, phone: live_ticket.phone_number)
      live_ticket.close!(user: global_admin)

      sign_in event_ops
      patch merge_support_ticket_path(live_ticket), params: { source_id: older.id }

      expect(live_ticket.reload).to be_open
    end

    it "rejects tickets with a different phone number" do
      sign_in global_admin
      patch merge_support_ticket_path(live_ticket), params: { source_id: pending_ticket.id }

      expect(flash[:alert]).to be_present
      expect(pending_ticket.reload.merged_into).to be_nil
    end

    it "denies merging in a ticket the user cannot see" do
      hidden = make_ticket(event: other_event, phone: live_ticket.phone_number)

      sign_in event_ops
      patch merge_support_ticket_path(live_ticket), params: { source_id: hidden.id }

      expect(response).to have_http_status(:redirect)
      expect(hidden.reload.merged_into).to be_nil
    end

    it "sends a merged ticket's page to the ticket that absorbed it" do
      older = make_ticket(event: live_event, phone: live_ticket.phone_number)

      sign_in event_ops
      patch merge_support_ticket_path(live_ticket), params: { source_id: older.id }
      get support_ticket_path(older)

      expect(response).to redirect_to(support_ticket_path(live_ticket))
    end

    it "keeps merged tickets out of the inbox" do
      older = make_ticket(event: live_event, phone: live_ticket.phone_number)

      sign_in event_ops
      patch merge_support_ticket_path(live_ticket), params: { source_id: older.id }
      get support_tickets_path

      expect(response.body).to include("ticket_#{live_ticket.id}")
      expect(response.body).not_to include("ticket_#{older.id}")
    end
  end

  describe "POST notes" do
    it "lets active event staff add a note to a pending ticket" do
      sign_in event_ops

      expect {
        post support_ticket_notes_path(pending_ticket), params: { note: { body: "Spoke to caller", note_type: "ops" } }
      }.to change { pending_ticket.notes.count }.by(1)
    end

    it "denies note removal of someone else's note to non-authors" do
      note = pending_ticket.notes.create!(author_user_id: global_admin.id, body: "Admin note", note_type: "ops")

      sign_in event_ops
      delete support_ticket_note_path(pending_ticket, note)

      expect(flash[:alert]).to be_present
      expect(Note.exists?(note.id)).to be(true)
    end
  end
end
