require "rails_helper"

RSpec.describe "Resyncing one participant to Airtable", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, airtable_base_id: "appFictional") }
  let(:participant_event) { create(:participant_event, event: event) }

  let(:admin) { create(:event_role_assignment, event: event, user: create(:user), role: "event_admin").user }

  before { sign_in admin }

  it "does nothing for an event with a base but no Airtable account" do
    expect { post resync_airtable_admin_event_participant_path(event, participant_event) }
      .not_to have_enqueued_job(AirtableJobs::PushRecordJob)
    expect(flash[:alert]).to include("isn't connected")
  end

  it "queues the push when the event has a token of its own" do
    event.update!(airtable_api_key: "patFictional", airtable_config_updated_by: admin)

    expect { post resync_airtable_admin_event_participant_path(event, participant_event) }
      .to have_enqueued_job(AirtableJobs::PushRecordJob).with(participant_event.id)
  end
end
