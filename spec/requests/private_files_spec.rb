require "rails_helper"

# Signed forms, travel proof, incident evidence and support media are only ever
# sent by an action that checks who is asking, never by an Active Storage link.
RSpec.describe "Private files", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, freedom_waivers_enabled: false) }
  let(:participant_event) { create(:participant_event, event: event) }
  let(:global_admin) { create(:user, global_role: "global_admin", incident_reports_access: true) }
  let(:event_admin) { create(:user) }
  let!(:event_admin_role) { create(:event_role_assignment, user: event_admin, event: event, role: "event_admin") }
  let(:other_event_admin) { create(:user).tap { |user| create(:event_role_assignment, user: user, event: create(:event), role: "event_admin") } }

  def attach(record, name)
    record.public_send(name).attach(io: file_fixture("headshot.png").open, filename: "file.png", content_type: "image/png")
    ActiveStorage::Attachment.find_by!(record: record, name: name)
  end

  def expect_file
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("image/png")
    expect(response.body.b).to eq(file_fixture("headshot.png").binread)
    expect(response.headers["Cache-Control"]).to eq("no-store")
  end

  def expect_storage_links_refused(attachment)
    routes = Rails.application.routes.url_helpers
    [
      routes.rails_storage_proxy_path(attachment, only_path: true),
      routes.rails_storage_redirect_path(attachment, only_path: true),
      routes.rails_storage_proxy_path(attachment.variant(resize_to_limit: [ 20, 20 ]), only_path: true),
      routes.rails_storage_redirect_path(attachment.variant(resize_to_limit: [ 20, 20 ]), only_path: true)
    ].each do |path|
      get path
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "an upload of a document signed on paper" do
    let(:document) { create(:custom_document, :physical, :dual_signer, event: event) }
    let(:consent) do
      create(:consent, participant_event: participant_event, consent_type: :custom_document, custom_document: document, status: :sent)
    end
    let!(:upload) { attach(consent, "physical_uploads") }
    let(:admin_path) do
      consent_upload_admin_event_participant_path(event, participant_event, consent_id: consent.id, upload_id: upload.id)
    end

    it "opens from the consents page for the event's staff, until their role ends" do
      sign_in event_admin
      get consents_admin_event_participant_path(event, participant_event)
      expect(response.body).to include(admin_path)

      get admin_path
      expect_file

      event_admin_role.destroy!
      get admin_path
      expect(response).to have_http_status(:redirect)
    end

    it "doesn't open for staff who can't see the details written on it" do
      limited = create(:event_role_assignment, event: event, role: "limited").user
      sign_in limited
      get consents_admin_event_participant_path(event, participant_event)
      expect(response).to have_http_status(:ok)
      expect(response.body).not_to include(admin_path)

      get admin_path
      expect(response).to have_http_status(:redirect)

      sign_in create(:event_role_assignment, event: event, role: "ops").user
      get admin_path
      expect_file
    end

    it "doesn't open for another event's staff or for someone signed out" do
      get admin_path
      expect(response).to have_http_status(:redirect)

      sign_in other_event_admin
      get admin_path
      expect(response).not_to have_http_status(:ok)
    end

    it "opens for the participant it belongs to and for nobody else" do
      user = create(:user)
      participant_event.participant.update!(user: user)
      path = dashboard_physical_upload_path(participant_event, document, upload_id: upload.id)

      sign_in user
      get dashboard_sign_document_path(participant_event, document)
      expect(response.body).to include(path)
      get path
      expect_file

      someone = create(:user)
      create(:participant, user: someone)
      sign_in someone
      get path
      expect(response).to redirect_to(root_path)
    end

    it "opens in the guardian portal until the registration is withdrawn" do
      minor = create(:participant_event, event: event, participant: create(:participant, date_of_birth: 15.years.ago))
      guardian_link = create(:guardian_participant_event, participant_event: minor)
      token = guardian_link.generate_invite_token!
      minor_consent = create(:consent, participant_event: minor, consent_type: :custom_document, custom_document: document, status: :sent)
      minor_upload = attach(minor_consent, "physical_uploads")

      get guardian_portal_physical_upload_path(token: token, custom_document_id: document.id, upload_id: minor_upload.id)
      expect_file

      get guardian_portal_physical_upload_path(token: token, custom_document_id: document.id, upload_id: upload.id)
      expect(response).to redirect_to(root_path)

      minor.set_by_staff!(:withdrawn)
      get guardian_portal_physical_upload_path(token: token, custom_document_id: document.id, upload_id: minor_upload.id)
      expect(response).not_to have_http_status(:ok)
    end

    it "has no working storage link" do
      expect_storage_links_refused(upload)
    end
  end

  describe "proof of an unaccompanied minor booking" do
    let!(:proof) { attach(participant_event, "um_proof") }

    it "opens for the event's staff only, and has no working storage link" do
      expect_storage_links_refused(proof)

      sign_in event_admin
      get um_proof_admin_event_participant_path(event, participant_event)
      expect_file

      sign_in other_event_admin
      get um_proof_admin_event_participant_path(event, participant_event)
      expect(response).not_to have_http_status(:ok)
    end

    it "is a 404 when the file itself is gone from storage" do
      proof.blob.service.delete(proof.blob.key)

      sign_in event_admin
      get um_proof_admin_event_participant_path(event, participant_event)
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "a file on an incident report" do
    let(:report) { create(:incident_report, event: event) }
    let(:comment) { report.comments.create!(user: global_admin, body: "Added a photo") }

    it "downloads for global admins only, from the report or a comment, and has no working storage link" do
      files = [ attach(report, "attachments"), attach(comment, "attachments") ]
      paths = files.map { |file| admin_incident_report_attachment_path(report, file) }
      files.each { |file| expect_storage_links_refused(file) }

      sign_in global_admin
      get admin_incident_report_path(report)
      expect(response.body).to include(*paths)
      paths.each do |path|
        get path
        expect_file
        expect(response.headers["Content-Disposition"]).to start_with("attachment")
      end

      sign_in event_admin
      paths.each do |path|
        get path
        expect(response).not_to have_http_status(:ok)
      end
    end

    it "isn't reachable through another report" do
      file = attach(report, "attachments")

      sign_in global_admin
      get admin_incident_report_attachment_path(create(:incident_report), file)
      expect(response).to redirect_to(root_path)
    end
  end

  describe "a photo sent to support" do
    let(:ticket) { Ticket.create!(channel: "whatsapp", phone_number: "+14155550122", status: "open", event: event) }
    let(:message) { ticket.ticket_messages.create!(direction: "inbound", channel: "whatsapp", body: "(media)") }
    let!(:photo) { attach(message, "media") }

    it "opens for staff who can see the ticket, and has no working storage link" do
      expect_storage_links_refused(photo)
      path = support_ticket_attachment_path(ticket, photo)

      sign_in event_admin
      get support_ticket_path(ticket)
      expect(response.body).to include(path)
      get path
      expect_file

      sign_in other_event_admin
      get path
      expect(response).not_to have_http_status(:ok)
    end
  end

  describe "photos and logos that pages link to" do
    it "still open from their storage link, with a headshot kept out of shared caches" do
      headshot = attach(participant_event.participant, "headshot")
      get Rails.application.routes.url_helpers.rails_storage_proxy_path(headshot, only_path: true)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("private")
      expect(response.headers["Cache-Control"]).not_to include("public")

      logo = attach(event, "logo")
      get Rails.application.routes.url_helpers.rails_storage_proxy_path(logo, only_path: true)
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to include("public")
    end
  end
end
