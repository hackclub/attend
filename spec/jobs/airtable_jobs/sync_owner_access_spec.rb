require "rails_helper"

# The sync writes participants' details into the Airtable account of whoever
# connected it or pasted its token, so it stops when that person's access does.
RSpec.describe "Airtable sync and its owner's access", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:series) { create(:event_series) }
  let(:event) { create(:event, event_series: series, airtable_base_id: "appFictional") }
  let!(:admin) { staff("event_admin") }
  let!(:participant_event) { create(:participant_event, event: event) }
  let!(:airtable) { stub_request(:any, /api\.airtable\.com/).to_return(status: 200, body: "{}") }

  def staff(role)
    create(:event_role_assignment, event: event, user: create(:user), role: role).user
  end

  def connect_as(user)
    event.create_airtable_connection!(connected_by: user, access_token: "fictional-access", refresh_token: "fictional-refresh",
      access_token_expires_at: 1.hour.from_now, refresh_token_expires_at: 60.days.from_now)
    allow_any_instance_of(Airtable::RecordsSync).to receive(:call) { |sync| sync.instance_variable_get(:@client).list_tables }
  end

  def save_settings_as(user, **settings)
    sign_in user
    patch admin_event_integrations_path(event), params: { event: settings }
    event.reload
  end

  TOKEN_SETTINGS = { airtable_api_key: "patFictional", airtable_sync_source_id: "sncFictional", airtable_sync_table_id: "tblFictional" }.freeze

  def run_sync
    WebMock.reset_executed_requests!
    AirtableJobs::SyncAllJob.perform_now
    event.reload
  end

  shared_examples "stops when they lose access" do
    it "syncs while they can manage integrations" do
      run_sync

      expect(airtable).to have_been_requested.at_least_once
      expect(event).not_to be_airtable_sync_paused
    end

    it "sends nothing once they have, and tells the event's admins" do
      owner_leaves

      expect { run_sync }.to have_enqueued_mail(AirtableMailer, :sync_owner_left).with(event: event, recipient: admin).once
      expect(airtable).not_to have_been_requested
      expect(event).to be_airtable_sync_paused
      expect { run_sync }.not_to have_enqueued_mail(AirtableMailer, :sync_owner_left)
    end
  end

  context "when they were removed from the event after connecting Airtable" do
    let(:owner) { staff("ops") }
    let(:owner_leaves) { owner.event_role_assignments.destroy_all }

    before { connect_as(owner) }

    include_examples "stops when they lose access"
  end

  context "when they were moved to a lower role after pasting a token" do
    let(:owner) { staff("ops") }
    let(:owner_leaves) { owner.event_role_assignments.sole.update!(role: "limited") }

    before { save_settings_as(owner, **TOKEN_SETTINGS) }

    include_examples "stops when they lose access"
  end

  context "when they were removed from the series" do
    let(:owner) { create(:series_role_assignment, event_series: series).user }
    let(:owner_leaves) { owner.series_role_assignments.destroy_all }

    before { connect_as(owner) }

    include_examples "stops when they lose access"
  end

  context "when the account of whoever connected it was deleted" do
    let(:owner) { staff("ops") }
    let(:owner_leaves) { AirtableConnection.where(event: event).update_all(connected_by_id: nil) }

    before { connect_as(owner) }

    include_examples "stops when they lose access"
  end

  describe "after they have left" do
    let(:former) { staff("ops") }

    before do
      save_settings_as(former, **TOKEN_SETTINGS)
      former.event_role_assignments.destroy_all
      sign_in admin
    end

    it "can't be started again on their token, by the button, a resync or another setting" do
      run_sync
      expect { post admin_event_trigger_airtable_sync_path(event) }.not_to have_enqueued_job(AirtableJobs::SyncAllJob)
      expect(flash[:alert]).to include("no longer manages")
      expect { post resync_airtable_admin_event_participant_path(event, participant_event) }
        .not_to have_enqueued_job(AirtableJobs::PushRecordJob)

      save_settings_as(admin, airtable_sync_source_id: "sncOther")
      expect(flash[:alert]).to include("no longer manages")
      run_sync
      expect(airtable).not_to have_been_requested
      expect(event).to be_airtable_sync_paused

      get admin_event_integrations_path(event)
      expect(response.body).to include("belongs to someone who no longer manages")
      expect(response.body).not_to include("Resume &amp; Sync Now")
    end

    it "starts again when a current admin pastes a token, even the same one" do
      run_sync
      expect { save_settings_as(admin, airtable_api_key: "patFictional") }.to have_enqueued_job(AirtableJobs::SyncAllJob).with(event.id)

      run_sync
      expect(airtable).to have_been_requested
    end
  end

  it "keeps syncing on a token saved before its owner was recorded, while the last saver has access" do
    event.update!(**TOKEN_SETTINGS, airtable_config_updated_by: admin)
    expect(event.airtable_token_saved_by_id).to be_nil

    run_sync

    expect(airtable).to have_been_requested
  end
end
