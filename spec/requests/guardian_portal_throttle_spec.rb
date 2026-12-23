require "rails_helper"

# Rack::Attack's rules are off in the test environment, so load the real ones
# by hand (see health_check_rack_attack_spec.rb).
RSpec.describe "Guardian portal rate limits", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event) }
  let(:participant_event) { create(:participant_event, event: event) }
  let(:token) { create(:guardian_participant_event, participant_event: participant_event).generate_invite_token! }
  let(:document) { create(:custom_document, :physical, :dual_signer, event: event, pages: 15) }
  let(:consent) do
    create(:consent, participant_event: participant_event, consent_type: :custom_document,
      custom_document: document, status: :sent, participant_signed_at: Time.current)
  end

  before do
    @original_store = Rack::Attack.cache.store
    Rack::Attack.cache.store = ActiveSupport::Cache::MemoryStore.new
    allow(ActiveRecord::Base.connection).to receive(:table_exists?).and_call_original
    allow(ActiveRecord::Base.connection).to receive(:table_exists?).with("solid_cache_entries").and_return(true)
    load Rails.root.join("config/initializers/rack_attack.rb")
    freeze_time
  end

  after do
    Rack::Attack.clear_configuration
    Rack::Attack.cache.store = @original_store
  end

  it "loads every photo of a long document, and the portal after it" do
    consent.physical_uploads.attach(Array.new(12) { |i|
      { io: StringIO.new("stand-in"), filename: "page-#{i}.jpg", content_type: "image/jpeg" }
    })
    document_path = guardian_portal_custom_document_path(token: token, custom_document_id: document.id)

    get document_path
    statuses = consent.physical_uploads.attachments.map do |upload|
      get guardian_portal_physical_upload_path(token: token, custom_document_id: document.id, upload_id: upload.id)
      response.status
    end
    get document_path

    expect(statuses).to eq([ 200 ] * 12)
    expect(response).to have_http_status(:ok)
  end

  it "still limits photos, further up" do
    path = guardian_portal_physical_upload_path(token: "unknown", custom_document_id: "x", upload_id: "y")

    120.times { get path }
    expect(response).to have_http_status(:not_found)

    get path
    expect(response).to have_http_status(:too_many_requests)
  end

  it "still limits opening the portal" do
    10.times { get guardian_invite_path(token: "unknown") }
    expect(response).to have_http_status(:not_found)

    get guardian_invite_path(token: "unknown")
    expect(response).to have_http_status(:too_many_requests)
  end
end
