require "rails_helper"

# Every event shares one DocuSeal key, so a template id typed in for one event
# can name a template Attend made for another.
RSpec.describe "Templates made for another event" do
  include Devise::Test::IntegrationHelpers

  let(:other_event) { create(:event) }
  let(:event) { create(:event, docuseal_waiver_template_id: "41", docuseal_freedom_waiver_template_id: "42") }
  let(:participant_event) { create(:participant_event, event: event) }
  let(:client) { instance_double(Docuseal::Client) }
  let(:owner) { other_event }

  before do
    allow(Docuseal::Client).to receive(:for).and_return(client)
    allow(client).to receive(:get_template).and_return({
      "external_id" => (Docuseal::DefaultTemplateSetup.external_id_for(owner, "waiver") if owner),
      "submitters" => [ { "name" => "Attendee" }, { "name" => "Parent/Legal Guardian" } ],
      "fields" => [ { "name" => "Another event's field" } ]
    })
    allow(client).to receive(:create_submission).and_return([
      { "role" => "Attendee", "slug" => "teen-slug", "submission_id" => 9 },
      { "role" => "Parent/Legal Guardian", "slug" => "guardian-slug", "submission_id" => 9 }
    ])
  end

  def jobs_and_consents
    create(:guardian_participant_event, participant_event: participant_event)
    adult = create(:participant_event, event: event, participant: create(:participant, date_of_birth: 18.years.ago - 2.months))
    document = create(:custom_document, event: event, docuseal_template_id: "43")
    {
      DocusealJobs::CreateMinorWaiverJob => create(:consent, participant_event: participant_event),
      DocusealJobs::CreateFreedomWaiverJob => create(:consent, :freedom_waiver, participant_event: participant_event),
      DocusealJobs::CreateAdultWaiverJob => create(:consent, participant_event: adult),
      DocusealJobs::CreateCustomDocumentJob => create(:consent, :custom_document, participant_event: participant_event, custom_document: document)
    }
  end

  it "are never issued to this event's participants" do
    jobs_and_consents.each do |job, consent|
      job.perform_now(consent.id)

      expect(consent.reload).to be_failed, job.name
      expect(consent.failure_reason).to start_with("template_from_another_event")
    end
    expect(client).not_to have_received(:create_submission)
  end

  it "aren't retried until the event points at a different template" do
    consent = create(:consent, participant_event: create(:participant_event, event: event,
      participant: create(:participant, date_of_birth: 18.years.ago - 2.months)))
    DocusealJobs::CreateAdultWaiverJob.perform_now(consent.id)

    expect(Docuseal::WaiverTemplate.retry_failed?(consent.reload)).to be(false)
    event.update!(docuseal_waiver_template_id: "51")
    expect(Docuseal::WaiverTemplate.retry_failed?(consent.reload)).to be(true)
  end

  describe "the template sync", type: :request do
    before { sign_in create(:event_role_assignment, event: event, user: create(:user), role: "event_admin").user }

    it "stores and shows nothing of them" do
      post admin_event_docuseal_template_sync_path(event, "waiver")

      expect(response).to redirect_to(admin_event_documents_path(event))
      expect(flash[:alert]).to include("belongs to another event")
      expect(event.reload.docuseal_field_mappings.to_s).not_to include("Another event's field")
    end

    context "with the event's own template" do
      let(:owner) { event }

      it "still syncs" do
        post admin_event_docuseal_template_sync_path(event, "waiver")

        expect(event.reload.docuseal_field_mappings.dig("waiver", "template_snapshot", "fields")).to be_present
      end
    end
  end

  [ "the event's own", "an organizer's own unmarked" ].each_with_index do |label, index|
    context "with #{label} template" do
      let(:owner) { index.zero? ? event : nil }

      it "sends the documents" do
        jobs_and_consents.each do |job, consent|
          job.perform_now(consent.id)
          expect(consent.reload).to be_sent, job.name
        end
      end
    end
  end
end
