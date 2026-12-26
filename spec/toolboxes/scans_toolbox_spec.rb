require "rails_helper"

RSpec.describe ScansToolbox, type: :toolbox do
  let(:event) { create(:event) }
  let(:actor) { create(:event_role_assignment, event: event, role: :ops).user }
  let(:registration) { create(:participant_event, event: event) }
  let(:context) { event.scan_contexts.find_by!(checks_in: true) }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Scanner Client", redirect_uri: "https://client.example.com/callback")
  end

  def run_tool(name, as: actor, **params)
    scopes = "events:read participants:read participants:write"
    token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: as.id, scopes: scopes)
    auth = Toolchest::AuthContext.new(resource_owner: as, scopes: token.scopes_array, token: token)
    call_tool("scans_#{name}", params: { "event_id" => event.id, **params.stringify_keys }, as: auth)
  end

  def json = JSON.parse(tool_response.text)

  def scan(registration: self.registration, context: self.context, at: Time.current)
    Scan.create!(participant_event: registration, scan_context: context, user: actor, scanned_at: at)
  end

  it "lists scan context settings without participant information for read-only staff" do
    reader = create(:user, global_role: :read_only)

    run_tool(:contexts, as: reader)
    expect(tool_response).to be_success
    expect(json.fetch("scan_contexts")).to include(a_hash_including("id" => context.id, "checks_in" => true))
    run_tool(:index, as: reader)
    expect(tool_response).to include_text("not authorized")
    run_tool(:undo, as: reader, participant_event_id: registration.id, scan_context_id: context.id)
    expect(tool_response).to include_text("not authorized")
  end

  it "filters history by context and registration and pages newest scans first" do
    pickup = event.scan_contexts.create!(name: "Pickup", kind: :pickup)
    first = scan(at: 5.minutes.ago)
    last = scan
    scan(context: pickup)
    scan(registration: create(:participant_event, event: event))

    filters = { participant_event_id: registration.id, scan_context_id: context.id, limit: 1 }
    run_tool(:index, **filters)
    expect(tool_response).to be_success
    expect(json).to include("total" => 2, "next_offset" => 1)
    expect(json.fetch("scans").sole).to include("id" => last.id, "participant_event_id" => registration.id)

    run_tool(:index, **filters, offset: 1)
    expect(json.fetch("scans").sole.fetch("id")).to eq(first.id)
    expect(json.fetch("next_offset")).to be_nil
  end

  it "describes undoing check-in without promising to clear a travel pickup mark" do
    description = described_class.tool_definitions.values.find { |tool| tool.tool_name == "scans_undo" }.description
    expect(description).to include("undo check-in")
    expect(description).not_to include("travel pickup")
  end

  it "only undoes scans in the required context and audits the removal" do
    first = scan
    second = scan
    pickup = scan(context: event.scan_contexts.create!(name: "Pickup", kind: :pickup))

    run_tool(:undo, participant_event_id: registration.id)
    expect(tool_response).to be_error
    expect(registration.scans.count).to eq(3)

    run_tool(:undo, participant_event_id: registration.id, scan_context_id: context.id)
    expect(tool_response).to be_success
    expect(json).to include("deleted_scans" => 2, "scan_context_id" => context.id)
    expect(Scan.where(id: [ first.id, second.id, pickup.id ]).pluck(:id)).to eq([ pickup.id ])
    log = AuditLog.for_record(registration).find_by!(action: :undo_check_in)
    expect(log.actor).to eq(actor)
    expect(log.event_id).to eq(event.id)
    expect(log.metadata).to include("source" => "mcp", "deleted_scans" => 2, "scan_context_id" => context.id)
  end

  it "refuses registrations and contexts from another event" do
    other = create(:event)
    other_registration = create(:participant_event, event: other)
    other_context = other.scan_contexts.first

    %i[index undo].each do |tool|
      run_tool(tool, participant_event_id: other_registration.id, scan_context_id: context.id)
      expect(tool_response).to include_text("Participant not found for this event")
      run_tool(tool, participant_event_id: registration.id, scan_context_id: other_context.id)
      expect(tool_response).to include_text("Invalid scan context")
    end
  end

  it "refuses all scan tools outside the connection's event scope" do
    other = create(:event)
    create(:event_role_assignment, event: other, user: actor)
    McpConnectionSetting.create!(application: application, resource_owner_id: actor.id).narrow_events!([ other.id ])

    %i[contexts index].each do |tool|
      run_tool(tool)
      expect(tool_response).to include_text("scoped to")
    end
    run_tool(:undo, participant_event_id: registration.id, scan_context_id: context.id)
    expect(tool_response).to include_text("scoped to")
  end
end
