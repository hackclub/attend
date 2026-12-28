require "rails_helper"
require "rake"

# Some documents need a minor's guardian on the same DocuSeal form. A form
# created before the guardian is on file has nowhere for them to sign, so none
# is created until then, and one that already exists never counts as signed.
RSpec.describe "Documents a minor's guardian co-signs", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:event) { create(:event, freedom_waivers_enabled: false) }
  let(:user) { create(:user) }
  let(:participant) { create(:participant, user: user, date_of_birth: 15.years.ago) }
  let!(:participant_event) { create(:participant_event, event: event, participant: participant) }
  let(:document) { create(:custom_document, :dual_signer, event: event, name: "Climbing Waiver") }
  let(:sign_path) { dashboard_sign_document_path(participant_event, document) }

  # A form issued before this rule, with the participant as its only signer.
  def participant_only_form(**attributes)
    create(:consent, participant_event: participant_event, consent_type: :custom_document, custom_document: document,
      status: :sent, docuseal_envelope_id: "sub_1", docuseal_participant_slug: "only-the-child", **attributes)
  end

  def add_guardian
    create(:guardian_participant_event, participant_event: participant_event)
  end

  def submission_completed(consent)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DOCUSEAL_WEBHOOK_SECRET").and_return("test_webhook_secret")
    post docuseal_api_v1_webhooks_path, headers: { "X-Webhook-Secret" => "test_webhook_secret", "Content-Type" => "application/json" },
      params: {
        "event_type" => "submission.completed",
        "data" => { "id" => "sub_1", "metadata" => { "consent_id" => consent.id } }
      }.to_json
  end

  describe "the participant's signing page" do
    before { sign_in user }

    it "asks for the guardian first" do
      expect { get sign_path }.not_to have_enqueued_job(DocusealJobs::CreateCustomDocumentJob)

      expect(response.body).to include("We need your guardian's details first")
    end

    it "doesn't show a participant-only form while there's no guardian" do
      participant_only_form

      get sign_path

      expect(response.body).not_to include("only-the-child")
      expect(response.body).to include("We need your guardian's details first")
    end

    it "replaces a participant-only form once there's a guardian" do
      consent = participant_only_form
      add_guardian

      expect { get sign_path }.to have_enqueued_job(DocusealJobs::CreateCustomDocumentJob).with(consent.id)
        .and have_enqueued_job(DocusealJobs::ArchiveSubmissionJob).with("sub_1", consent.docuseal_host)

      expect(response.body).not_to include("only-the-child")
      expect(consent.reload).to have_attributes(status: "pending", docuseal_envelope_id: nil)
    end

    it "prepares it straight away for an adult" do
      participant.update!(date_of_birth: 25.years.ago)

      expect { get sign_path }.to have_enqueued_job(DocusealJobs::CreateCustomDocumentJob)
    end
  end

  it "asks the guardian to sign when they open a document issued without them" do
    consent = participant_only_form
    token = add_guardian.generate_invite_token!

    expect { get guardian_portal_custom_document_path(token: token, custom_document_id: document.id) }
      .to have_enqueued_job(DocusealJobs::CreateCustomDocumentJob).with(consent.id, "guardian")

    expect(response).to have_http_status(:ok)
    expect(consent.reload).to be_pending
  end

  describe "when a participant-only form is completed" do
    it "doesn't count as signed" do
      consent = participant_only_form

      submission_completed(consent)

      expect(response).to have_http_status(:ok)
      expect(consent.reload).not_to be_signed
    end

    it "is issued again with the guardian on it, if there is one by then" do
      consent = participant_only_form
      add_guardian

      expect { submission_completed(consent) }.to have_enqueued_job(DocusealJobs::CreateCustomDocumentJob).with(consent.id)

      expect(consent.reload).to be_pending
    end

    it "doesn't count as signed when the signature is pulled from DocuSeal" do
      consent = participant_only_form
      client = instance_double(Docuseal::Client, get_submission: {
        "submitters" => [ { "slug" => "only-the-child", "completed_at" => Time.current.iso8601 } ]
      })
      allow(Docuseal::Client).to receive(:for).and_return(client)

      consent.sync_from_docuseal!

      expect(consent.reload).not_to be_signed
    end

    it "counts as signed for an adult" do
      participant.update!(date_of_birth: 25.years.ago)
      consent = participant_only_form

      submission_completed(consent)

      expect(consent.reload).to be_signed
    end
  end

  describe "rake guardian_signatures:reissue_missing" do
    before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?("guardian_signatures:reissue_missing") }

    def run_task(env = {})
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("APPLY").and_return(env["APPLY"])
      task = Rake::Task["guardian_signatures:reissue_missing"]
      task.reenable
      task.invoke
    end

    it "lists documents already signed without the guardian, and re-issues them when told to" do
      consent = participant_only_form.tap { |c| c.update!(status: :signed, signed_at: Time.current) }
      add_guardian

      expect { run_task }.to output(/1 document signed without the guardian.*would re-issue/m).to_stdout
      expect(consent.reload).to be_signed

      expect { expect { run_task("APPLY" => "1") }.to output(/re-issued/).to_stdout }
        .to have_enqueued_job(DocusealJobs::CreateCustomDocumentJob).with(consent.id)
      expect(consent.reload).to be_pending

      expect { run_task("APPLY" => "1") }.to output(/0 documents/).to_stdout
    end

    it "leaves alone documents the guardian signed too, and adults'" do
      gpe = add_guardian
      participant_only_form(docuseal_guardian_slug: "g", guardian_participant_event: gpe).update!(status: :signed)
      adult = create(:participant_event, event: event, participant: create(:participant, date_of_birth: 18.years.ago - 1.month))
      create(:consent, :signed, participant_event: adult, consent_type: :custom_document, custom_document: document,
        docuseal_envelope_id: "sub_2", docuseal_participant_slug: "adult")

      expect { run_task }.to output(/0 documents/).to_stdout
    end
  end
end
