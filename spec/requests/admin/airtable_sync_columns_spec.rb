require "rails_helper"

# Ops may run the Airtable sync, but the export page keeps some fields from
# them, so a sync they set up leaves those columns blank.
RSpec.describe "What an Airtable sync includes", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:series) { create(:event_series) }
  let(:event) { create(:event, event_series: series, airtable_base_id: "appFictional") }
  let(:admin) { staff("event_admin") }
  let(:ops) { staff("ops") }
  let!(:participant_event) do
    create(:participant_event, event: event).tap do |pe|
      pe.create_accommodation!(gender_identity: "female")
      pe.create_accessibility!(uses_wheelchair: true, step_free_required: true)
      pe.create_dietary!(diet_type: "vegan")
      pe.create_safeguarding_info!(high_support_flag: true, freedom_waiver_granted: true, can_leave_unaccompanied: true)
      pe.emergency_contacts.create!(name: "Robin Rivers", phone: "+14155550123")
    end
  end

  SENSITIVE_CELLS = {
    "Gender Identity" => "female",
    "Uses Wheelchair" => "true",
    "Step Free Required" => "true",
    "High Support" => "true",
    "Freedom Waiver Granted" => "true",
    "Can Leave Unaccompanied" => "true",
    "Emergency Contact Name" => "Robin Rivers",
    "Emergency Contact Phone" => "+14155550123"
  }.freeze

  def staff(role)
    create(:event_role_assignment, event: event, user: create(:user), role: role).user
  end

  def connect_as(user)
    event.create_airtable_connection!(connected_by: user, access_token: "fictional-access", refresh_token: "fictional-refresh",
      access_token_expires_at: 1.hour.from_now, refresh_token_expires_at: 60.days.from_now)
    event.update_columns(airtable_config_updated_by_id: user.id)
  end

  def save_settings_as(user, **settings)
    sign_in user
    patch admin_event_integrations_path(event), params: { event: settings }
  end

  def save_token_as(user)
    save_settings_as(user, airtable_api_key: "patFictional", airtable_sync_source_id: "sncFictional", airtable_sync_table_id: "tblFictional")
  end

  # The row the Sync API gets for an event with a pasted token.
  def token_row
    CSV.parse(Airtable::SyncService.new(Event.find(event.id)).serialize_all_to_csv([ participant_event.reload ]), headers: true).first.to_h
  end

  # The row the records API gets for a connected event.
  def connected_row
    rows = nil
    allow_any_instance_of(Airtable::RecordsSync).to receive(:call) { |_, given| rows = given }
    Airtable::SyncService.new(Event.find(event.id)).sync_via_records
    rows.fetch(participant_event.id)
  end

  def expect_blank(row)
    expect(row.keys).to eq(Airtable::SyncService::SYNC_COLUMNS)
    expect(row.slice(*SENSITIVE_CELLS.keys).compact).to be_empty
    expect(row).to include("Email" => participant_event.participant.email, "Diet Type" => "vegan")
  end

  it "leaves blank what ops can't export when ops connected Airtable" do
    connect_as(ops)

    expect_blank(connected_row)
  end

  it "leaves the same blank when ops pasted the token" do
    save_token_as(ops)

    expect_blank(token_row)
  end

  it "fills everything in for an event admin or a series member" do
    connect_as(admin)
    expect(connected_row).to include(SENSITIVE_CELLS)

    event.airtable_connection.destroy!
    event.reload
    connect_as(create(:series_role_assignment, event_series: series).user)
    expect(connected_row).to include(SENSITIVE_CELLS)
  end

  it "blanks them once ops change where an event admin's token writes, until an event admin takes it over again" do
    save_token_as(admin)
    expect(token_row).to include(SENSITIVE_CELLS)

    save_settings_as(ops, airtable_sync_source_id: "sncOther")
    expect_blank(token_row)

    save_settings_as(admin, airtable_api_key: "patFictional")
    expect(token_row).to include(SENSITIVE_CELLS)
  end

  it "clears cells that an earlier sync filled in" do
    connect_as(ops)
    event.update_columns(airtable_sync_table_id: "tblOurs")
    base = "https://api.airtable.com/v0"
    stub_request(:get, "#{base}/meta/bases/appFictional/tables").to_return(status: 200, headers: { "Content-Type" => "application/json" },
      body: { tables: [ { id: "tblOurs", name: "Ours", fields: Airtable::SyncService::SYNC_COLUMNS.map { |c| { name: c } } } ] }.to_json)
    stub_request(:get, %r{\A#{Regexp.escape(base)}/appFictional/tblOurs}).to_return(status: 200, headers: { "Content-Type" => "application/json" },
      body: { records: [ { id: "recOurs", fields: { "Participant Event ID" => participant_event.id, **SENSITIVE_CELLS } } ] }.to_json)
    write = stub_request(:patch, %r{\A#{Regexp.escape(base)}/appFictional/tblOurs}).to_return(status: 200, body: "{}")
    allow_any_instance_of(Airtable::RecordsSync).to receive(:sleep)

    Airtable::SyncService.new(Event.find(event.id)).sync_via_records

    expect(write.with { |request|
      fields = JSON.parse(request.body)["records"].sole["fields"]
      SENSITIVE_CELLS.keys.all? { |column| fields.key?(column) && fields[column].nil? }
    }).to have_been_requested
  end

  it "tells staff on the integrations page which columns are blank" do
    save_token_as(ops)
    get admin_event_integrations_path(event)
    expect(response.body).to include("These columns are left blank", "High Support")

    save_token_as(admin)
    get admin_event_integrations_path(event)
    expect(response.body).not_to include("These columns are left blank")
  end
end
