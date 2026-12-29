require "rails_helper"

# A registration can have two guardians, but each DocuSeal form is issued to
# one of them by name. Only that guardian may be given its signing link.
RSpec.describe "Guardian portal forms issued to one guardian", type: :request do
  include ActiveJob::TestHelper

  let(:event) { create(:event, freedom_waivers_enabled: true) }
  let(:participant_event) { create(:participant_event, event: event) }
  let!(:first_link) do
    create(:guardian_participant_event, participant_event: participant_event, created_at: 1.day.ago,
      guardian: create(:guardian, legal_first_name: "Avery"))
  end
  let!(:second_link) do
    create(:guardian_participant_event, participant_event: participant_event,
      guardian: create(:guardian, legal_first_name: "Blake"))
  end
  let(:document) { create(:custom_document, :guardian_only, event: event) }

  before do
    # Nobody has signed yet, as far as DocuSeal knows.
    client = instance_double(Docuseal::Client, get_submission: { "submitters" => [] })
    allow(Docuseal::Client).to receive(:for).and_return(client)
  end

  def issued_form(type, **attributes)
    create(:consent, participant_event: participant_event, consent_type: type, status: :sent,
      docuseal_envelope_id: "sub_#{type}", docuseal_guardian_slug: "form-for-avery",
      guardian_participant_event: first_link, participant_signed_at: Time.current, **attributes)
  end

  def signing_path(type, link)
    token = link.generate_invite_token!
    case type
    when :waiver then guardian_portal_waiver_path(token: token)
    when :freedom_waiver then guardian_portal_freedom_waiver_path(token: token)
    else guardian_portal_custom_document_path(token: token, custom_document_id: document.id)
    end
  end

  %i[waiver freedom_waiver custom_document].each do |type|
    it "shows the #{type.to_s.humanize(capitalize: false)} form to the guardian it names and nobody else" do
      issued_form(type, **(type == :custom_document ? { custom_document: document } : {}))

      get signing_path(type, first_link)
      expect(response.body).to include("form-for-avery")

      get signing_path(type, second_link)
      expect(response).to redirect_to(guardian_portal_step_path(token: second_link.invite_token, step: "consents"))
      expect(response.body).not_to include("form-for-avery")
      expect(flash[:notice]).to include("issued to Avery")
    end
  end

  it "goes by the registration's first guardian for a form that names no link" do
    issued_form(:waiver, guardian_participant_event: nil)

    get signing_path(:waiver, first_link)
    expect(response.body).to include("form-for-avery")

    get signing_path(:waiver, second_link)
    expect(response).to have_http_status(:redirect)
  end

  it "tells the other guardian on the consents step who has to sign" do
    issued_form(:waiver)
    issued_form(:freedom_waiver)

    get guardian_portal_step_path(token: second_link.generate_invite_token!, step: "consents")
    expect(response.body).to include("This form was issued to Avery")
    expect(response.body).not_to include("Sign the waiver")

    get guardian_portal_step_path(token: first_link.generate_invite_token!, step: "consents")
    expect(response.body).to include("Sign the waiver")
    expect(response.body).not_to include("This form was issued to")
  end

  it "records whichever guardian confirmed a paper document" do
    paper = create(:custom_document, :physical, :dual_signer, event: event)
    consent = create(:consent, participant_event: participant_event, consent_type: :custom_document,
      custom_document: paper, status: :sent, guardian_participant_event: first_link)
    consent.physical_uploads.attach(io: StringIO.new("stand-in"), filename: "signed.jpg", content_type: "image/jpeg")

    post guardian_portal_verify_physical_document_path(token: second_link.generate_invite_token!, custom_document_id: paper.id),
      params: { confirm_accurate: "1", reviewed_upload_ids: consent.physical_uploads.attachments.map(&:id) }

    expect(consent.reload).to be_signed
    expect(consent.guardian_participant_event).to eq(second_link)
  end
end
