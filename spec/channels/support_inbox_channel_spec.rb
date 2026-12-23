require "rails_helper"

RSpec::Matchers.define_negated_matcher :not_include, :include

RSpec.describe SupportInboxChannel, type: :channel do
  let(:event) { create(:event, name: "Example Live Hackathon", starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:other_event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:past_event) { create(:event, starts_at: 4.weeks.ago, ends_at: 2.weeks.ago, registration_open_at: 6.weeks.ago, registration_close_at: 5.weeks.ago) }

  let(:ops) { staff(event) }
  let(:global_admin) { create(:user, global_role: "global_admin") }
  let(:phone) { "+14155550111" }

  def staff(event, role: "ops")
    create(:user).tap { |user| EventRoleAssignment.create!(user: user, event: event, role: role) }
  end

  def make_ticket(event: nil)
    Ticket.create!(channel: "sms", phone_number: phone, status: "open", event: event)
  end

  # What the viewer's open inbox receives for a change, as one string.
  def received_by(user, ticket, change: "updated", params: {}, **payload)
    stub_connection(current_user: user)
    subscribe(params)
    subscription.send(:deliver, { ticket_id: ticket.id, change: change, **payload }.as_json)
    transmissions.join
  end

  it "takes support staff and nobody else" do
    stub_connection(current_user: ops)
    subscribe
    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_from(described_class::STREAM)

    [ create(:user), staff(event, role: "safeguarding_lead"), staff(event, role: "read_only") ].each do |user|
      stub_connection(current_user: user)
      subscribe
      expect(subscription).to be_rejected
    end
  end

  it "puts only the ticket's id on the shared stream" do
    ticket = nil
    expect { ticket = make_ticket }
      .to have_broadcasted_to(described_class::STREAM).with { |data| expect(data).to eq("ticket_id" => ticket.id, "change" => "created") }

    ticket = make_ticket(event: event)
    expect { ticket.update!(assigned_to: ops) }
      .to have_broadcasted_to(described_class::STREAM).with(ticket_id: ticket.id, change: "updated")
    expect { TicketMessage.create!(ticket: ticket, direction: "inbound", channel: "sms", body: "Hello") }
      .to have_broadcasted_to(described_class::STREAM).with(ticket_id: ticket.id, change: "updated")
  end

  it "sends a new ticket's row and notification to its own event's staff" do
    html = received_by(ops, make_ticket(event: event), change: "created")

    expect(html).to include('action="prepend"', "Example Live Hackathon", 'target="ticket_notifications"')
  end

  it "sends nothing about another event's ticket" do
    ticket = make_ticket(event: other_event)

    expect(received_by(ops, ticket, change: "created")).to be_empty
    expect(received_by(ops, ticket)).to be_empty
    expect(received_by(global_admin, ticket)).to include(phone)
  end

  it "sends unlinked tickets only to staff who may work the pending queue" do
    ticket = make_ticket

    expect(received_by(ops, ticket)).to include(phone)
    expect(received_by(staff(past_event), ticket)).to be_empty
  end

  it "names the contact only to staff of an event they're registered for" do
    participant = Participant.create!(legal_first_name: "Mika", legal_last_name: "Faraway", email: "mika@example.com", phone: phone)
    create(:participant_event, participant: participant, event: other_event)
    ticket = make_ticket
    ticket.update!(subject: participant)

    expect(received_by(ops, ticket)).not_to include("Faraway")
    expect(received_by(staff(other_event), ticket)).to include("Faraway")
  end

  it "names the assignee only once they've confirmed their place on the event" do
    assignee = create(:user, name: "Quinn Placeholder", email: "quinn@example.com")
    place = EventRoleAssignment.create!(user: assignee, event: event, role: "ops", pending_acceptance: true)
    ticket = make_ticket(event: event)
    ticket.update!(assigned_to: assignee)

    expect(received_by(ops, ticket)).to include("quinn@example.com").and(not_include("Quinn Placeholder"))

    place.update!(pending_acceptance: false)
    expect(received_by(ops, ticket)).to include("Quinn Placeholder")
  end

  it "takes the row away when a ticket moves to an event the viewer doesn't staff" do
    ticket = make_ticket

    expect { ticket.update!(event: other_event) }
      .to have_broadcasted_to(described_class::STREAM).with(ticket_id: ticket.id, change: "updated", previous_event_id: nil)
    html = received_by(ops, ticket, previous_event_id: nil)

    expect(html).to include('action="remove"')
    expect(html).not_to include(phone)
  end

  it "stops once the viewer's role is gone, without a new connection" do
    ticket = make_ticket(event: event)
    stub_connection(current_user: ops)
    subscribe
    ops.event_role_assignments.destroy_all
    subscription.send(:deliver, { "ticket_id" => ticket.id, "change" => "updated" })

    expect(transmissions).to be_empty
  end

  it "leaves the rows of a filtered inbox alone" do
    ticket = make_ticket(event: event)

    expect(received_by(ops, ticket, params: { rows: "false" })).to be_empty
    html = received_by(ops, ticket, change: "created", params: { rows: "false" })
    expect(html).to include('target="ticket_notifications"')
    expect(html).not_to include('target="tickets"')
  end
end
