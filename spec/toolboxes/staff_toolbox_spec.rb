require "rails_helper"

RSpec.describe StaffToolbox, type: :toolbox do
  let(:event) { create(:event) }
  let(:actor) { create(:event_role_assignment, event: event, role: :ops).user }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Staff Client", redirect_uri: "https://client.example.com/callback")
  end

  def run_tool(name, as: actor, **params)
    token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: as.id, scopes: "events:read tickets:read")
    auth = Toolchest::AuthContext.new(resource_owner: as, scopes: token.scopes_array, token: token)
    call_tool("staff_#{name}", params: params.stringify_keys, as: auth)
  end

  def json = JSON.parse(tool_response.text)

  it "finds incident staff by a visible name or email and hides pending workers' names" do
    colleague = create(:user, name: "Riley Brook", email: "riley@example.com")
    pending = create(:user, name: "Jordan Doe", email: "invited@example.com")
    create(:event_role_assignment, user: colleague, event: event, role: :ops)
    create(:event_role_assignment, user: pending, event: event, role: :ops, pending_acceptance: true)

    run_tool(:index, event_slug: event.slug, query: "bRoOk")
    expect(tool_response).to be_success
    expect(json.fetch("staff").sole).to include("user_id" => colleague.id, "role" => "ops", "pending_acceptance" => false)

    run_tool(:index, event_id: event.id, query: "invited@")
    expect(json.fetch("staff").sole).to include("user_id" => pending.id, "name" => nil, "pending_acceptance" => true)
    run_tool(:index, event_id: event.id, query: "Jordan")
    expect(json.fetch("staff")).to be_empty
  end

  it "lists volunteers without treating them as incident staff" do
    volunteer = event.event_volunteers.create!(user: create(:user), pending_acceptance: true)

    run_tool(:volunteers, event_id: event.id)
    expect(json.fetch("volunteers").sole).to include("user_id" => volunteer.user_id, "pending_acceptance" => true)
    run_tool(:index, event_id: event.id)
    expect(json.fetch("staff").pluck("user_id")).not_to include(volunteer.user_id)
  end

  it "finds eligible assignees for linked, sender-matched, and shared-queue tickets" do
    other = create(:event)
    outside = create(:event_role_assignment, event: other).user
    reader = create(:user, global_role: :read_only)
    admin = create(:user, global_role: :global_admin)
    unrelated_admin = create(:user, global_role: :global_admin)
    ticket = Ticket.create!(channel: "sms", status: "open", phone_number: "+14155550111", event: event, assigned_to: admin)

    run_tool(:ticket_assignees, ticket_id: ticket.id)
    expect(json.fetch("assignees").pluck("user_id")).to contain_exactly(actor.id, admin.id)
    expect(json.fetch("assignees").pluck("user_id")).not_to include(unrelated_admin.id)

    ticket.update!(event: nil, sender_event_ids: [ event.id, other.id ])
    run_tool(:ticket_assignees, ticket_id: ticket.id)
    expect(json.fetch("assignees").pluck("user_id")).to contain_exactly(actor.id, admin.id)

    ticket.update!(sender_event_ids: [])
    run_tool(:ticket_assignees, ticket_id: ticket.id)
    expect(json.fetch("assignees").pluck("user_id")).to contain_exactly(actor.id, admin.id)
    expect(tool_response.text).not_to include(outside.email)

    run_tool(:ticket_assignees, ticket_id: ticket.id, as: admin)
    expect(json.fetch("assignees").pluck("user_id")).to contain_exactly(actor.id, outside.id, admin.id)

    ticket.update!(assigned_to: outside)
    run_tool(:ticket_assignees, ticket_id: ticket.id)
    expect(json.fetch("assignees").pluck("user_id")).to contain_exactly(actor.id, outside.id)

    run_tool(:ticket_assignees, ticket_id: ticket.id, as: reader)
    expect(tool_response).to include_text("not authorized")
  end

  it "finds a series organizer for ticket assignment without adding them to the incident picker" do
    series = create(:event_series)
    event.update!(event_series: series)
    organizer = create(:series_role_assignment, event_series: series, role: :organizer).user
    ticket = Ticket.create!(channel: "sms", status: "open", phone_number: "+14155550111", event: event)

    run_tool(:ticket_assignees, ticket_id: ticket.id)
    expect(json.fetch("assignees").pluck("user_id")).to include(organizer.id)
    run_tool(:index, event_id: event.id)
    expect(json.fetch("staff").pluck("user_id")).not_to include(organizer.id)
  end

  it "checks both event access and connection restrictions" do
    other = create(:event)
    ticket = Ticket.create!(channel: "sms", status: "open", phone_number: "+14155550111")
    %i[index volunteers].each do |tool|
      run_tool(tool, event_id: other.id)
      expect(tool_response).to include_text("don't have access")
    end

    create(:event_role_assignment, event: other, user: actor)
    McpConnectionSetting.create!(application: application, resource_owner_id: actor.id).narrow_events!([ other.id ])

    %i[index volunteers].each do |tool|
      run_tool(tool, event_id: event.id)
      expect(tool_response).to include_text("scoped to")
    end
    run_tool(:ticket_assignees, ticket_id: ticket.id)
    expect(tool_response).to include_text("isn't linked to any event")
  end
end
