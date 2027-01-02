require "rails_helper"

RSpec.describe "Event files", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:staff) { create(:event_role_assignment, event: event, role: :ops).user }
  let(:user) { create(:user) }
  let(:participant) { create(:participant, user: user, date_of_birth: 18.years.ago - 1.day) }
  let(:registration) { create(:participant_event, participant: participant, event: event) }
  let(:url) { "https://docs.google.com/document/d/example/edit?tab=t.0" }
  let(:resource) { event.event_resources.create!(title: "Itinerary", external_url: url) }

  def upload
    fixture_file_upload("headshot.png", "image/png")
  end

  it "keeps new uploads private, including at the underlying storage URL" do
    sign_in staff
    post admin_event_files_path(event), params: { event_resource: { title: "Venue map", file: upload, shared_at: Time.current } }
    expect(response).to redirect_to(admin_event_files_path(event))
    map = event.event_resources.sole
    expect(map.shared_at).to be_nil
    follow_redirect!
    expect(response.body).to include("Venue map", "Staff only", share_admin_event_file_path(event, map))
    expect(response.body).not_to include(dashboard_event_file_path(map))

    get admin_event_file_path(event, map)
    expect(response.body.b).to eq(file_fixture("headshot.png").binread)

    complete_registration(registration)
    sign_in user
    get dashboard_event_file_path(map)
    expect(response).to have_http_status(:not_found)
    get Rails.application.routes.url_helpers.rails_storage_proxy_path(map.file, only_path: true)
    expect(response).to have_http_status(:not_found)

    map.update!(shared_at: Time.current)
    get dashboard_event_path(registration)
    expect(response.body).to include("Venue map", dashboard_event_file_path(map))
    get dashboard_event_file_path(map)
    expect(response.body.b).to eq(file_fixture("headshot.png").binread)
    expect(response.headers["Cache-Control"]).to eq("no-store")
  end

  it "serves a shared PDF inline without changing registration or requiring a signature" do
    complete_registration(registration)
    bytes = Prawn::Document.new { |pdf| pdf.text "Event itinerary" }.render
    pdf = Rack::Test::UploadedFile.new(StringIO.new(bytes), "application/pdf", true, original_filename: "itinerary.pdf")

    sign_in staff
    post admin_event_files_path(event), params: { event_resource: { title: "Itinerary", file: pdf } }
    itinerary = event.event_resources.sole
    patch share_admin_event_file_path(event, itinerary)
    expect(registration.reload).to be_confirmed

    sign_in user
    get dashboard_event_file_path(itinerary)
    expect(response.media_type).to eq("application/pdf")
    expect(response.headers["Content-Disposition"]).to start_with("inline")
    expect(response.body.b).to eq(bytes.b)

    sign_in staff
    delete admin_event_file_path(event, itinerary)
    sign_in user
    get dashboard_event_file_path(itinerary)
    expect(response).to have_http_status(:not_found)
  end

  it "shares a Google Doc using an Attend link and revokes that link on unshare" do
    sign_in staff
    post admin_event_files_path(event), params: { event_resource: { title: "Itinerary", external_url: url } }
    doc = event.event_resources.sole
    expect(doc.shared_at).to be_nil
    audit = AuditLog.find_by!(record: doc, action: :record_create)
    expect([ audit.metadata, audit.changed_fields ].to_json).not_to include(url)
    patch share_admin_event_file_path(event, doc)
    follow_redirect!
    expect(response.body).to include("Copy participant link", dashboard_event_file_path(doc))

    complete_registration(registration)
    sign_in user
    get dashboard_event_path(registration)
    expect(response.body).to include("Itinerary", "docs.google.com", dashboard_event_file_path(doc))
    expect(response.body).not_to include(url)
    get dashboard_event_file_path(doc)
    expect(response).to redirect_to(url)
    expect(response.headers["Cache-Control"]).to include("no-store")

    sign_in staff
    patch unshare_admin_event_file_path(event, doc)
    sign_in user
    get dashboard_event_path(registration)
    expect(response.body).not_to include(dashboard_event_file_path(doc))
    get dashboard_event_file_path(doc)
    expect(response).to have_http_status(:not_found)

    sign_in staff
    expect { delete admin_event_file_path(event, doc) }.to change(EventResource, :count).by(-1)
  end

  it "checks the viewer's live confirmation for this event even with a copied link" do
    resource.update!(shared_at: Time.current)
    get dashboard_event_file_path(resource)
    expect(response).to have_http_status(:redirect)
    expect(response.location).not_to eq(url)

    complete_registration(create(:participant_event, participant: participant))
    sign_in user
    get dashboard_event_file_path(resource)
    expect(response).to have_http_status(:not_found)

    registration.update_columns(status: "complete") # stale, missing requirements
    get dashboard_event_path(registration)
    expect(response.body).not_to include(dashboard_event_file_path(resource))
    get dashboard_event_file_path(resource)
    expect(response).to have_http_status(:not_found)

    complete_registration(registration)
    registration.set_by_staff!(:withdrawn)
    get dashboard_event_file_path(resource)
    expect(response).to have_http_status(:not_found)
  end

  it "does not let limited staff or staff of another event manage files" do
    sign_in create(:event_role_assignment, event: event, role: :limited).user
    get admin_event_files_path(event)
    expect(response).to have_http_status(:redirect)
    patch share_admin_event_file_path(event, resource)
    expect(resource.reload.shared_at).to be_nil

    sign_in staff
    other = create(:event)
    other_doc = other.event_resources.create!(title: "Other", external_url: url)
    patch share_admin_event_file_path(event, other_doc)
    expect(other_doc.reload.shared_at).to be_nil
    expect { delete admin_event_file_path(other, other_doc) }.not_to change(EventResource, :count)
  end

  it "rejects unsafe links, missing or conflicting sources, unsupported files and signed blob IDs" do
    sign_in staff
    blob = ActiveStorage::Blob.create_and_upload!(io: file_fixture("headshot.png").open, filename: "existing.png")
    [
      {}, { external_url: "javascript:alert(1)" }, { external_url: "https://user@example.com" },
      { file: upload, external_url: url }, { file: fixture_file_upload("evidence.txt", "text/plain") },
      { file: Rack::Test::UploadedFile.new(file_fixture("evidence.txt"), "application/pdf", true, original_filename: "fake.pdf") },
      { file: blob.signed_id }
    ].each do |attributes|
      expect {
        post admin_event_files_path(event), params: { event_resource: attributes.merge(title: "Invalid") }
      }.not_to change(EventResource, :count)
      expect(response).to have_http_status(:unprocessable_content)
    end
  end
end
