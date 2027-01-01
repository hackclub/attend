require "rails_helper"

RSpec.describe "Api::V1 registration site setup", type: :request do
  include ActiveJob::TestHelper

  let(:event) { create(:event) }
  let(:staff) { create(:user) }
  let(:headers) { { "Authorization" => "Bearer #{EventApiToken.generate_for(event, user: staff, name: "Site").token}" } }

  before { allow(Resolv).to receive(:getaddresses).and_return([ "93.184.216.34" ]) }

  def json = JSON.parse(response.body)

  describe "registration site origins" do
    it "saves the origins, normalised" do
      put api_v1_event_registration_site_path(event), headers: headers, as: :json,
        params: { registration_site: { origins: [ "https://Register.Example.com/", "https://register.example.com" ] } }

      expect(response).to have_http_status(:ok), response.body
      expect(json.dig("registration_site", "origins")).to eq([ "https://register.example.com" ])

      get api_v1_event_registration_site_path(event), headers: headers
      expect(json.dig("registration_site", "origins")).to eq([ "https://register.example.com" ])
    end

    it "refuses an origin that isn't https" do
      put api_v1_event_registration_site_path(event), headers: headers, as: :json,
        params: { registration_site: { origins: [ "http://register.example.com" ] } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(event.reload.registration_site_origins).to be_empty
    end
  end

  describe "webhook endpoints" do
    it "creates an endpoint and shows its secret once" do
      post api_v1_event_webhook_endpoints_path(event), headers: headers, as: :json,
        params: { url: "https://hooks.example.com/attend", description: "Registration site" }

      expect(response).to have_http_status(:created), response.body
      expect(json.dig("webhook_endpoint", "secret")).to start_with("whsec_")
      expect(json.dig("webhook_endpoint", "event_types")).to eq(%w[registration.created registration.status_changed])

      get api_v1_event_webhook_endpoints_path(event), headers: headers
      expect(json["webhook_endpoints"].sole).to include("url" => "https://hooks.example.com/attend", "enabled" => true)
      expect(json["webhook_endpoints"].sole).not_to have_key("secret")
    end

    it "refuses an address inside a private network" do
      post api_v1_event_webhook_endpoints_path(event), headers: headers, as: :json, params: { url: "https://169.254.169.254/" }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(event.webhook_endpoints).to be_empty
    end

    it "pauses, resumes, rotates, tests and removes an endpoint" do
      endpoint = event.webhook_endpoints.create!(url: "https://hooks.example.com/attend")
      old_secret = endpoint.secret

      patch api_v1_event_webhook_endpoint_path(event, endpoint), headers: headers, as: :json, params: { enabled: false }
      expect(json.dig("webhook_endpoint", "enabled")).to be(false)
      patch api_v1_event_webhook_endpoint_path(event, endpoint), headers: headers, as: :json, params: { enabled: true }
      expect(json.dig("webhook_endpoint", "enabled")).to be(true)

      post rotate_secret_api_v1_event_webhook_endpoint_path(event, endpoint), headers: headers
      expect(json.dig("webhook_endpoint", "secret")).to start_with("whsec_")
      expect(endpoint.reload.secret).not_to eq(old_secret)

      expect { post test_api_v1_event_webhook_endpoint_path(event, endpoint), headers: headers }
        .to have_enqueued_job(WebhookDeliveryJob)
      expect(response).to have_http_status(:accepted)

      get api_v1_event_webhook_endpoint_deliveries_path(event, endpoint), headers: headers
      expect(json["deliveries"].sole).to include("event_type" => "webhook.test", "status" => "pending")

      delete api_v1_event_webhook_endpoint_path(event, endpoint), headers: headers
      expect(response).to have_http_status(:no_content)
      expect(event.webhook_endpoints.reload).to be_empty
    end

    it "keeps another event's key out" do
      endpoint = event.webhook_endpoints.create!(url: "https://hooks.example.com/attend")
      other = { "Authorization" => "Bearer #{EventApiToken.generate_for(create(:event), user: staff, name: "Other").token}" }

      get api_v1_event_webhook_endpoints_path(event), headers: other
      expect(response).to have_http_status(:forbidden)

      delete api_v1_event_webhook_endpoint_path(event, endpoint), headers: other
      expect(response).to have_http_status(:forbidden)
      expect(endpoint.reload).to be_present
    end

    it "lets an event admin in with their own token, and nobody else on the team" do
      admin = create(:user)
      create(:event_role_assignment, event: event, user: admin, role: "event_admin")
      ops = create(:user)
      create(:event_role_assignment, event: event, user: ops, role: "ops")

      get api_v1_event_webhook_endpoints_path(event), headers: { "Authorization" => "Bearer #{MobileToken.generate_for(admin).token}" }
      expect(response).to have_http_status(:ok)

      get api_v1_event_webhook_endpoints_path(event), headers: { "Authorization" => "Bearer #{MobileToken.generate_for(ops).token}" }
      expect(response).to have_http_status(:forbidden)
    end
  end
end
