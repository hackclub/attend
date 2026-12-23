require "rails_helper"

RSpec::Matchers.define_negated_matcher :not_include, :include

RSpec.describe "Naming the assignee of a support ticket", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:other_event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:viewer) { staff("Viewer Example", "viewer@example.com") }
  let(:assignee) { staff("Quinn Placeholder", "quinn@example.com", pending: true) }
  let(:place) { assignee.event_role_assignments.sole }

  def staff(name, email, pending: false)
    create(:user, name: name, email: email).tap do |user|
      EventRoleAssignment.create!(user: user, event: event, role: "ops", pending_acceptance: pending)
    end
  end

  def make_ticket(**attributes)
    Ticket.create!(channel: "sms", phone_number: "+14155550111", status: "open", assigned_to: assignee, **attributes)
  end

  def inbox(as: viewer)
    sign_in User.find(as.id)
    get support_tickets_path
    page = Nokogiri::HTML(response.body)
    [ page.at_css("#tickets").text, page.at_css("select[name=assignee]").text ]
  end

  def tool_output(ticket)
    toolbox = TicketsToolbox.new(params: { "ticket_id" => ticket.id })
    allow(toolbox).to receive(:current_user).and_return(User.find(viewer.id))
    toolbox.show
    JSON.parse(toolbox.instance_variable_get(:@_response)[:content].first[:text])["assigned_to"]
  end

  {
    "linked to the event" => -> { { event: event } },
    "from a sender known at the event" => -> { { sender_event_ids: [ event.id, other_event.id ] } },
    "in the shared queue" => -> { {} }
  }.each do |kind, attributes|
    it "shows only the email on a ticket #{kind} until the assignee confirms their place" do
      ticket = make_ticket(**instance_exec(&attributes))

      expect(inbox).to all(include("quinn@example.com").and(not_include("Quinn Placeholder")))
      expect(tool_output(ticket)).to eq("quinn@example.com")

      place.update!(pending_acceptance: false)

      expect(inbox).to all(include("Quinn Placeholder"))
      expect(tool_output(ticket.reload)).to eq("Quinn Placeholder")
    end
  end

  it "doesn't go by a place confirmed at an event the viewer doesn't staff" do
    EventRoleAssignment.create!(user: assignee, event: other_event, role: "ops")
    make_ticket(sender_event_ids: [ event.id, other_event.id ])

    expect(inbox).to all(not_include("Quinn Placeholder"))
  end

  it "names them to a global admin and to themselves" do
    make_ticket(event: event)

    expect(inbox(as: create(:user, global_role: "global_admin"))).to all(include("Quinn Placeholder"))
    expect(inbox(as: assignee)).to all(include("Quinn Placeholder"))
  end
end
