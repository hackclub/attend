require "rails_helper"

RSpec.describe "Admin::EventWebhooks", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:event) { create(:event) }
  let(:admin) { create(:user).tap { |user| create(:event_role_assignment, event: event, user: user, role: "event_admin") } }

  before do
    allow(Resolv).to receive(:getaddresses).and_return([ "93.184.216.34" ])
    sign_in admin
  end

  it "shows the registration site section on the API access page" do
    endpoint = event.webhook_endpoints.create!(url: "https://hooks.example.com/attend")
    Webhooks::TestEvent.deliver_later(endpoint)
    event.update!(registration_site_origins: [ "https://register.example.com" ])

    get admin_event_api_access_path(event)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Your own registration site")
    expect(response.body).to include("https://register.example.com")
    expect(response.body).to include("https://hooks.example.com/attend")
    expect(response.body).to include("webhook.test")
    expect(response.body).not_to include(endpoint.secret)
  end

  it "saves the site's addresses, one per line" do
    patch admin_event_registration_site_path(event),
      params: { registration_site_origins: "https://register.example.com\nhttps://staging.example.com/" }

    expect(response).to redirect_to(admin_event_api_access_path(event))
    expect(event.reload.registration_site_origins).to eq(%w[https://register.example.com https://staging.example.com])
    expect(AuditLog.where(record: event, action: "update").last.changed_fields).to have_key("registration_site_origins")
  end

  it "adds an endpoint and shows its secret on the next page only" do
    post admin_event_webhooks_path(event), params: { url: "https://hooks.example.com/attend" }

    endpoint = event.webhook_endpoints.sole
    follow_redirect!
    expect(response.body).to include(endpoint.secret)

    get admin_event_api_access_path(event)
    expect(response.body).not_to include(endpoint.secret)
  end

  it "says why an address was refused" do
    post admin_event_webhooks_path(event), params: { url: "http://hooks.example.com/attend" }

    expect(event.webhook_endpoints).to be_empty
    expect(flash[:alert]).to include("must use https")
  end

  it "tests, switches back on and removes an endpoint" do
    endpoint = event.webhook_endpoints.create!(url: "https://hooks.example.com/attend")
    endpoint.disable!("Switched off after 20 deliveries in a row failed")

    post admin_enable_event_webhook_path(event, endpoint)
    expect(endpoint.reload).to be_enabled

    expect { post admin_test_event_webhook_path(event, endpoint) }.to have_enqueued_job(WebhookDeliveryJob)

    delete admin_event_webhook_path(event, endpoint)
    expect(event.webhook_endpoints.reload).to be_empty
  end

  it "is for event admins: ops can't add an endpoint" do
    ops = create(:user).tap { |user| create(:event_role_assignment, event: event, user: user, role: "ops") }
    sign_in ops

    post admin_event_webhooks_path(event), params: { url: "https://hooks.example.com/attend" }

    expect(event.webhook_endpoints).to be_empty
  end
end
