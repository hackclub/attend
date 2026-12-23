require "rails_helper"

# A guardian's phone is typed in by the participant or by staff. It only opens
# the portal center once the guardian has saved it through their own link.
RSpec.describe "Signing in to the guardian portal center by phone", type: :request do
  include ActiveJob::TestHelper

  let(:phone) { "+12025550123" }
  let(:guardian) { create(:guardian, :with_address, email: "parent@example.com", phone: phone) }
  let!(:link) { create(:guardian_participant_event, guardian: guardian) }

  around do |example|
    original = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    example.run
  ensure
    Rails.cache = original
  end

  before do
    allow(TurnstileVerifier).to receive_messages(verify: true, site_key: nil)
    allow(TwilioVerifyService).to receive(:available?).and_return(true)
    allow_any_instance_of(TwilioVerifyService).to receive(:check).and_return(true)
  end

  def sign_in_by_phone
    post guardian_portal_center_request_code_path, params: { contact: phone }
    post guardian_portal_center_verify_path, params: { code: "123456" }
  end

  def save_details(link, number = phone)
    patch guardian_portal_update_step_path(token: link.generate_invite_token!, step: "details"),
      params: { guardian: { legal_first_name: "Jane", legal_last_name: "Guardian", email: guardian.email, phone: number }, relationship: "Parent" }
  end

  it "doesn't text or accept a number the guardian hasn't confirmed" do
    expect { sign_in_by_phone }.not_to have_enqueued_job(StartGuardianPortalVerificationJob)

    get guardian_portal_center_portals_path
    expect(response).to redirect_to(guardian_portal_center_path)
  end

  it "accepts it once they have saved it through their own link, for that registration only" do
    other = create(:guardian_participant_event, guardian: guardian,
      participant_event: create(:participant_event, event: create(:event, name: "Second Jam")))
    save_details(link)
    expect(link.reload.phone_confirmed_at).to be_present

    expect { sign_in_by_phone }.to have_enqueued_job(StartGuardianPortalVerificationJob)
    get guardian_portal_center_portals_path
    expect(response.body).to include(link.participant_event.event.name)
    expect(response.body).not_to include("Second Jam")

    post guardian_portal_center_open_path(id: other.id)
    expect(response.location).not_to include("/guardian/portal/")
    expect(other.reload.invite_token).to be_nil
  end

  it "asks for a changed number to be confirmed again" do
    link.update!(phone_confirmed_at: Time.current)
    guardian.update!(phone: "+12025550188")
    expect(link.reload.phone_confirmed_at).to be_nil

    save_details(link, "+12025550123")
    expect(link.reload.phone_confirmed_at).to be_present
  end

  it "never accepts a number that is the participant's too" do
    link.update!(phone_confirmed_at: Time.current)
    link.participant_event.participant.update_columns(phone: phone)

    expect { sign_in_by_phone }.not_to have_enqueued_job(StartGuardianPortalVerificationJob)
  end

  it "keeps the guardian's and the participant's numbers apart when either changes" do
    participant = link.participant_event.participant

    expect(participant.update(phone: phone)).to be(false)
    expect(participant.errors[:phone]).to include("cannot be the same as a parent or guardian's phone number")
    expect(guardian.update(phone: participant.reload.phone)).to be(false)
    expect(guardian.errors[:phone]).to include("cannot be the same as the participant's phone number")
  end

  describe "importing a sheet with one number for parent and participant" do
    let(:event) { create(:event) }
    let(:row) do
      { "Email" => "kid@example.com", "First Name" => "Pat", "Last Name" => "Example", "Phone Number" => phone,
        "Parent First Name" => "Jane", "Parent Last Name" => "Guardian", "Parent Email" => "jane.guardian@example.com",
        "Parent Phone" => phone }
    end

    def import_with_job
      rows = [ row.transform_keys { |header| CsvImportService.column_for(header) } ]
      batch = ImportBatch.create!(event: event, status: :pending, total_count: 1, send_invitations: false, rows_data: rows)
      ProcessImportBatchJob.perform_now(batch.id)
      batch.reload
      [ batch.imported_count, batch.errors_data.map { |error| error["error"] } ]
    end

    def import_with_service
      result = CsvImportService.new(event: event, send_invitations: false).import([ row.keys.to_csv, row.values.to_csv ].join)
      [ result.imported_count, result.errors.map { |error| error[:error] } ]
    end

    %i[import_with_job import_with_service].each do |import|
      it "imports the row with a note (#{import})" do
        expect(send(import)).to match([ 1, [ a_string_including("same as the participant's phone") ] ])
        expect(event.participant_events.sole.guardians.sole.phone).to eq(phone)
      end

      it "keeps the parent's number when the new one is a sibling's (#{import})" do
        sibling = create(:guardian_participant_event, participant_event: create(:participant_event, event: event),
          guardian: create(:guardian, email: "jane.guardian@example.com", phone: "+12025550188"))
        sibling.participant_event.participant.update!(phone: phone)

        expect(send(import)).to match([ 1, [ a_string_including("kept the parent's number on file") ] ])
        expect(sibling.guardian.reload.phone).to eq("+12025550188")
      end
    end
  end
end
