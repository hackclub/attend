require "rails_helper"

# Health records and safeguarding information, through the router with the real
# policies.
RSpec.describe "MCP health and safeguarding tools", type: :toolbox do
  let(:event) { create(:event) }
  let(:registration) { create(:participant_event, event: event) }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Fictional Client", redirect_uri: "https://client.example.com/callback")
  end

  before { Current.reset }
  after { Current.reset }

  def auth_for(role, on: event)
    @auths ||= {}
    @auths[[ role, on ]] ||= begin
      user = create(:event_role_assignment, event: on, user: create(:user), role: role).user
      token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id,
        scopes: "medical:read medical:write safeguarding:read safeguarding:write")
      Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)
    end
  end

  def call_as(role, tool, on: event, to: registration, **params)
    Current.reset
    call_tool(tool, params: { "participant_event_id" => to.id, **params }.deep_stringify_keys, as: auth_for(role, on: on))
    JSON.parse(tool_response.text) if tool_response.success?
  end

  writes = {
    "medical_update" => { requires_refrigeration: true },
    "medical_update_dietary" => { diet_type: "vegan" },
    "medical_update_accessibility" => { has_adhd: true },
    "safeguarding_update" => { high_support_flag: true }
  }

  writes.each do |tool, change|
    it "#{tool} saves for event admins and safeguarding leads, with an audit row" do
      %w[event_admin safeguarding_lead].each do |role|
        person = create(:participant_event, event: event)
        body = nil
        expect { body = call_as(role, tool, to: person, **change) }.to change(AuditLog, :count).by(1)
        expect(body.values.grep(Hash).first).to include(change.deep_stringify_keys)
        expect(AuditLog.order(:created_at).last).to have_attributes(event: event, actor: auth_for(role).resource_owner)
      end
    end

    it "#{tool} refuses ops, limited, other events' staff, connections scoped elsewhere and empty calls" do
      %w[ops limited].each do |role|
        call_as(role, tool, **change)
        expect(tool_response).to be_error, role
      end
      call_as("event_admin", tool, on: create(:event), **change)
      expect(tool_response).to be_error
      call_as("event_admin", tool)
      expect(tool_response).to be_error

      McpConnectionSetting.create!(application: application, resource_owner_id: auth_for("event_admin").resource_owner.id.to_s)
        .narrow_events!([ create(:event).id ])
      call_as("event_admin", tool, **change)
      expect(tool_response).to be_error

      registration.reload
      expect([ registration.medical, registration.dietary, registration.accessibility, registration.safeguarding_info ]).to all(be_nil)
    end
  end

  it "changes only the health fields passed, and clears on an empty string" do
    registration.create_dietary!(diet_type: "halal", intolerances: "Lactose", cross_contamination_risk: true)
    call_as("event_admin", "medical_update_dietary", notes: "No nuts", intolerances: "", diet_type: nil)

    expect(registration.reload.dietary).to have_attributes(diet_type: "halal", intolerances: nil, notes: "No nuts", cross_contamination_risk: true)

    call_as("event_admin", "medical_update_dietary", diet_type: "carnivore")
    expect(tool_response).to be_error
  end

  booleans = {
    "medical_update" => :has_anaphylaxis_risk, "medical_update_dietary" => :cross_contamination_risk,
    "medical_update_accessibility" => :uses_wheelchair, "safeguarding_update" => :can_leave_unaccompanied
  }

  booleans.each do |tool, field|
    it "#{tool} takes only true or false for #{field}" do
      [ "flase", "yes", "", 1, [ true ] ].each do |value|
        call_as("event_admin", tool, field => value)
        expect(tool_response).to be_error, value.inspect
        expect(tool_response).to include_text("must be true or false")
      end
      registration.reload
      expect([ registration.medical, registration.dietary, registration.accessibility, registration.safeguarding_info ]).to all(be_nil)

      expect(call_as("event_admin", tool, field => "true").values.grep(Hash).first).to include(field.to_s => true)
      expect(call_as("event_admin", tool, field => "false").values.grep(Hash).first).to include(field.to_s => false)
    end
  end

  it "keeps typed text out of the log" do
    fields = %i[neurodivergent_notes distance_limitations unavailable_times mobility_needs other_needs]
    call_as("event_admin", "medical_update_accessibility", needs_captioning: true, **fields.index_with { "Ask Wrenna Quill" })

    log = AuditLog.order(:created_at).last
    expect(log.changed_fields).to include("needs_captioning" => [ false, true ], **fields.to_h { |field| [ field.to_s, "[REDACTED]" ] })
    expect(log.attributes.to_s).not_to match(/wrenna/i)
  end

  it "shows ops only the accessibility fields on their admin page" do
    registration.create_accessibility!(has_autism: true, neurodivergent_notes: "Likes a plan", noise_sensitivity: true,
      distance_limitations: "500 metres", unavailable_times: "Friday evenings", mobility_needs: "Walks with a cane",
      sensory_needs: "Quiet corner", communication_needs: "Written instructions", religious_practices: "Friday prayer",
      uses_wheelchair: true, other_needs: "Front row seat")

    full = call_as("limited", "medical_show")
    expect(full["detail_level"]).to eq("full")
    expect(full["accessibility"]).to include("has_autism" => true, "neurodivergent_notes" => "Likes a plan",
      "distance_limitations" => "500 metres", "unavailable_times" => "Friday evenings",
      "mobility_needs" => "Walks with a cane", "religious_practices" => "Friday prayer")

    limited = call_as("ops", "medical_show")
    expect(limited["detail_level"]).to eq("limited")
    expect(limited["accessibility"]).to eq("uses_wheelchair" => true, "step_free_required" => false,
      "needs_captioning" => false, "needs_large_print" => false, "needs_sign_language" => false,
      "other_needs" => "Front row seat")
  end

  describe "safeguarding_show" do
    it "returns the info and every emergency contact, for those who may see it" do
      registration.create_safeguarding_info!(authorized_pickup_adults: "Aunt Fictional", high_support_flag: true)
      EmergencyContact.create!(participant_event: registration, name: "Second Person", phone: "+12025550188", priority: 2)
      link = create(:guardian_participant_event, participant_event: registration, guardian: create(:guardian))
      EmergencyContact.create!(guardian_participant_event: link, name: "First Person", phone: "+12025550199", priority: 1)

      body = call_as("safeguarding_lead", "safeguarding_show")
      expect(body["safeguarding"]).to include("authorized_pickup_adults" => "Aunt Fictional", "high_support_flag" => true)
      expect(body["emergency_contacts"].map { |contact| contact["name"] }).to eq([ "First Person", "Second Person" ])
      expect(body["emergency_contacts"].first["guardian_name"]).to eq(link.guardian.full_name)

      %w[ops limited].each do |role|
        call_as(role, "safeguarding_show")
        expect(tool_response).to be_error, role
      end
    end
  end

  describe "safeguarding_update" do
    it "leaves what wasn't passed alone" do
      registration.create_safeguarding_info!(authorized_pickup_adults: "Aunt Fictional", can_leave_unaccompanied: true)
      call_as("event_admin", "safeguarding_update", other_instructions: "Call first")

      expect(registration.reload.safeguarding_info).to have_attributes(authorized_pickup_adults: "Aunt Fictional",
        can_leave_unaccompanied: true, other_instructions: "Call first")
      expect(AuditLog.order(:created_at).last.changed_fields.to_s).not_to include("Call first")
    end

    it "sets the freedom waiver by hand only where the event uses them" do
      event.update!(freedom_waivers_enabled: true)
      call_as("safeguarding_lead", "safeguarding_update", freedom_waiver_granted: true)
      expect(registration.reload.safeguarding_info).to be_freedom_waiver_granted

      event.update!(freedom_waivers_enabled: false)
      call_as("safeguarding_lead", "safeguarding_update", freedom_waiver_granted: false)
      expect(tool_response).to be_error
      expect(registration.reload.safeguarding_info).to be_freedom_waiver_granted
    end

    it "says so rather than pretending to restrict an adult" do
      adult = create(:participant_event, event: event, participant: create(:participant, date_of_birth: 18.years.ago - 2.months))
      call_as("event_admin", "safeguarding_update", to: adult, can_leave_unaccompanied: false)
      expect(tool_response).to be_error
      expect(tool_response).to include_text("can_leave_unaccompanied")
    end
  end
end
