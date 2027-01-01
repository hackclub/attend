require "rails_helper"

RSpec.describe TicketsToolbox do
  let(:event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:ops) do
    create(:user).tap { |user| EventRoleAssignment.create!(user: user, event: event, role: "ops") }
  end
  let(:ticket) { Ticket.create!(channel: "sms", phone_number: "+14155550111", status: "open", event: event) }

  def run(action, params = {}, actor: ops)
    toolbox = described_class.new(params: params.transform_keys(&:to_s))
    allow(toolbox).to receive(:current_user).and_return(actor)
    catch(:halt) { toolbox.public_send(action) }
    toolbox.instance_variable_get(:@_response)[:content].first[:text]
  end

  describe "tickets_index" do
    it "pages through the visible inbox in newest activity order" do
      older = ticket
      newer = Ticket.create!(channel: "sms", phone_number: "+14155550112", status: "open", event: event, last_message_at: 1.hour.ago)
      older.update!(last_message_at: 2.hours.ago)
      Ticket.create!(channel: "sms", phone_number: "+14155550113", status: "open", event: create(:event))

      first = JSON.parse(run(:index, { limit: 1 }))
      expect(first).to include("total" => 2, "offset" => 0, "next_offset" => 1)
      expect(first.fetch("tickets").sole.fetch("id")).to eq(newer.id)

      last = JSON.parse(run(:index, { limit: 1, offset: first.fetch("next_offset") }))
      expect(last).to include("total" => 2, "offset" => 1, "next_offset" => nil)
      expect(last.fetch("tickets").sole.fetch("id")).to eq(older.id)
    end
  end

  describe "tickets_assign" do
    it "assigns to someone who can open the ticket, and unassigns" do
      run(:assign, { ticket_id: ticket.id, user_id: ops.id })
      expect(ticket.reload.assigned_to).to eq(ops)

      run(:assign, { ticket_id: ticket.id })
      expect(ticket.reload.assigned_to).to be_nil
    end

    it "refuses someone who can't open the ticket" do
      outsider = create(:user, name: "Outside Example")

      expect(run(:assign, { ticket_id: ticket.id, user_id: outsider.id })).not_to include("Outside Example")
      expect(ticket.reload.assigned_to).to be_nil
    end
  end

  it "treats a null reply body as missing" do
    expect(run(:reply, { ticket_id: ticket.id, body: nil })).to include("Missing required parameter: body")
    expect(ticket.ticket_messages).to be_empty
  end

  describe "tickets_show" do
    it "leaves out texts about reports to HQ and staff alerts" do
      { "Broadcast message" => "Doors open at nine", "Incident reports" => "Your report was received",
        "Staff notifications" => "New reply on your ticket" }.each do |source, body|
        TicketMessage.create!(ticket: ticket, direction: "outbound", channel: "sms", automated: true, body: body,
                              raw_payload: { "source" => source })
      end

      messages = JSON.parse(run(:show, { ticket_id: ticket.id }))["messages"]

      expect(messages.map { |m| m["body"] }).to eq([ "Doors open at nine" ])
    end
  end
end
