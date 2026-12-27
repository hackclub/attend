require "rails_helper"

# The page an event's own registration site sends participants to for their
# signatures. The token in the path is the only credential.
RSpec.describe "Hosted signing page", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, registration_site_origins: [ "https://register.example.com" ]) }
  let(:user) { create(:user) }
  let(:participant) { create(:participant, user: user, email: user.email, date_of_birth: (18.years.ago - 1.month).to_date) }
  let!(:registration) { create(:participant_event, participant: participant, event: event, status: :in_progress) }
  let(:return_url) { "https://register.example.com/documents/done" }
  let(:signing) { RegistrationToken.generate_for(registration, user: user, purpose: :signing, return_url: return_url) }

  it "shows the document to sign, without signing anyone in" do
    create(:consent, participant_event: registration, status: :sent, docuseal_envelope_id: "sub-1", docuseal_participant_slug: "wslug")
    client = instance_double(Docuseal::Client)
    allow(Docuseal::Client).to receive(:for).and_return(client)
    allow(client).to receive(:get_submission).and_return("submitters" => [ { "slug" => "wslug", "completed_at" => nil } ])

    get registration_signing_path(token: signing.token)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("wslug")
    expect(response.body).to include(event.name)

    # Nothing on Attend opens for the browser that held the link.
    get dashboard_path
    expect(response).not_to have_http_status(:ok)
  end

  it "prepares the documents when the page is opened first" do
    expect { get registration_signing_path(token: signing.token) }
      .to have_enqueued_job(DocusealJobs::CreateAdultWaiverJob)

    expect(response).to have_http_status(:ok)
  end

  it "says so once everything is signed, and sends the participant back to the event's site" do
    create(:consent, :signed, participant_event: registration, participant_signed_at: Time.current)

    get registration_signing_path(token: signing.token)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Continue registering")

    post registration_signing_finish_path(token: signing.token)
    expect(response).to redirect_to(return_url)

    # The link has done its job.
    get registration_signing_path(token: signing.token)
    expect(response).to have_http_status(:not_found)
  end

  it "doesn't open for an API token, an expired link or a made-up one" do
    api = RegistrationToken.generate_for(registration, user: user)

    get registration_signing_path(token: api.token)
    expect(response).to have_http_status(:not_found)

    get registration_signing_path(token: "attr_nope")
    expect(response).to have_http_status(:not_found)

    signing
    travel_to(2.hours.from_now) { get registration_signing_path(token: signing.token) }
    expect(response).to have_http_status(:not_found)
  end

  it "stops sending people to an address the event has since removed" do
    signing
    event.update!(registration_site_origins: [])

    post registration_signing_finish_path(token: signing.token)

    expect(response).to have_http_status(:not_found)
    expect(response.headers["Location"]).to be_nil
  end

  it "reports which documents are signed to the page's poll" do
    consent = create(:consent, :signed, participant_event: registration, participant_signed_at: Time.current)

    get registration_signing_status_path(token: signing.token)

    expect(JSON.parse(response.body)).to eq("signed_consent_ids" => [ consent.id.to_s ])
  end

  it "keeps a withdrawn registration's link shut", :fiat_registrations do
    signing
    registration.update_columns(status: "withdrawn")

    get registration_signing_path(token: signing.token)

    expect(response).to have_http_status(:not_found)
  end
end
