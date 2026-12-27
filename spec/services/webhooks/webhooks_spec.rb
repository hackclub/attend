require "rails_helper"

RSpec.describe "Registration webhooks" do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event) }

  before { allow(Resolv).to receive(:getaddresses).and_return([ "93.184.216.34" ]) }

  def endpoint_for(event, url: "https://hooks.example.com/attend")
    event.webhook_endpoints.create!(url: url)
  end

  describe Webhooks::UrlGuard do
    it "accepts a public https address" do
      expect(described_class.problem_with("https://hooks.example.com/attend")).to be_nil
    end

    it "refuses anything that isn't https, or that carries credentials" do
      expect(described_class.problem_with("http://hooks.example.com/attend")).to eq("must use https")
      expect(described_class.problem_with("https://user:pass@hooks.example.com/")).to eq("must not include a username or password")
      expect(described_class.problem_with("ftp://hooks.example.com/")).to be_present
      expect(described_class.problem_with("not a url")).to be_present
    end

    it "refuses an address inside a private network, however it is spelled" do
      %w[https://127.0.0.1/ https://10.1.2.3/ https://169.254.169.254/latest/meta-data https://[::1]/ https://[::ffff:10.0.0.1]/].each do |url|
        expect(described_class.problem_with(url)).to eq("must be a public address"), url
      end
    end

    it "refuses a name that resolves to a private address" do
      allow(Resolv).to receive(:getaddresses).with("internal.example.com").and_return([ "93.184.216.34", "10.0.0.5" ])

      expect(described_class.problem_with("https://internal.example.com/hook")).to eq("must be a public address")
    end

    it "refuses a name that doesn't resolve" do
      allow(Resolv).to receive(:getaddresses).and_return([])

      expect(described_class.problem_with("https://nowhere.example.com/")).to eq("couldn't be resolved")
    end
  end

  describe Webhooks::Signature do
    it "signs the timestamp and the body with the endpoint's secret" do
      header = described_class.header(secret: "whsec_test", body: '{"a":1}', timestamp: 1_700_000_000)
      expected = OpenSSL::HMAC.hexdigest("SHA256", "whsec_test", '1700000000.{"a":1}')

      expect(header).to eq("t=1700000000,v1=#{expected}")
    end
  end

  describe WebhookEndpoint do
    it "makes its own secret, and keeps it encrypted" do
      endpoint = endpoint_for(event)

      expect(endpoint.secret).to start_with("whsec_")
      expect(endpoint.ciphertext_for(:secret)).not_to include(endpoint.secret)
    end

    it "caps how many an event can have" do
      WebhookEndpoint::MAX_PER_EVENT.times { |i| endpoint_for(event, url: "https://hooks.example.com/#{i}") }

      expect(event.webhook_endpoints.new(url: "https://hooks.example.com/more")).not_to be_valid
    end

    it "switches itself off after enough failures in a row, and a success resets the count" do
      endpoint = endpoint_for(event)

      (WebhookEndpoint::DISABLE_AFTER_FAILURES - 1).times { endpoint.record_failure! }
      endpoint.record_success!
      endpoint.record_failure!
      expect(endpoint.reload).to be_enabled

      (WebhookEndpoint::DISABLE_AFTER_FAILURES - 1).times { endpoint.record_failure! }
      expect(endpoint.reload).not_to be_enabled
      expect(endpoint.disabled_reason).to include("in a row failed")
    end
  end

  describe "dispatch" do
    it "queues a delivery to each of the event's endpoints when a registration changes status" do
      endpoint = endpoint_for(event)
      endpoint_for(create(:event), url: "https://hooks.example.com/other-event")
      registration = create(:participant_event, event: event, status: :in_progress)
      endpoint.webhook_deliveries.delete_all

      expect {
        registration.transition_to!(:withdrawn, cause: :withdrawn)
      }.to change(WebhookDelivery, :count).by(1).and have_enqueued_job(WebhookDeliveryJob)

      delivery = endpoint.webhook_deliveries.reload.sole
      expect(delivery.event_type).to eq("registration.status_changed")
      expect(delivery.payload).to include("type" => "registration.status_changed", "event" => { "id" => event.id, "slug" => event.slug })
      expect(delivery.payload["registration"]).to include(
        "id" => registration.id, "participant_id" => registration.participant_id,
        "status" => "withdrawn", "previous_status" => "in_progress"
      )
    end

    it "sends registration.created for a new registration, with no personal details in the payload" do
      endpoint = endpoint_for(event)

      registration = create(:participant_event, event: event, status: :in_progress)

      delivery = endpoint.webhook_deliveries.find_by(event_type: "registration.created")
      expect(delivery).to be_present
      expect(delivery.payload.dig("registration", "id")).to eq(registration.id)
      expect(delivery.payload.to_json).not_to include(registration.participant.email)
    end

    it "never lets a failure to queue a delivery stop the status change" do
      endpoint_for(event)
      registration = create(:participant_event, event: event, status: :in_progress)
      allow(WebhookDeliveryJob).to receive(:perform_later).and_raise(StandardError, "queue down")

      expect { registration.transition_to!(:withdrawn, cause: :withdrawn) }.not_to raise_error
      expect(registration.reload).to be_withdrawn
    end

    it "sends nothing to an endpoint that is switched off" do
      endpoint_for(event).disable!("Paused")

      expect { create(:participant_event, event: event, status: :in_progress) }.not_to change(WebhookDelivery, :count)
    end
  end

  describe "delivery" do
    let(:endpoint) { endpoint_for(event) }
    let(:delivery) { Webhooks::TestEvent.deliver_later(endpoint) }

    it "posts the signed payload and records the success" do
      request = stub_request(:post, "https://hooks.example.com/attend").to_return(status: 204)

      WebhookDeliveryJob.perform_now(delivery.id)

      expect(delivery.reload).to be_delivered
      expect(delivery.attempts).to eq(1)
      expect(endpoint.reload.last_success_at).to be_present
      expect(request.with { |sent|
        timestamp, signature = sent.headers["Attend-Signature"].match(/\At=(\d+),v1=(\h+)\z/).captures
        sent.headers["Attend-Event"] == "webhook.test" && sent.headers["Attend-Delivery"] == delivery.id &&
          signature == OpenSSL::HMAC.hexdigest("SHA256", endpoint.secret, "#{timestamp}.#{sent.body}") &&
          JSON.parse(sent.body)["type"] == "webhook.test"
      }).to have_been_made.once
    end

    it "retries a failed delivery later, and gives up after the last attempt" do
      stub_request(:post, "https://hooks.example.com/attend").to_return(status: 500)

      expect { WebhookDeliveryJob.perform_now(delivery.id) }.to have_enqueued_job(WebhookDeliveryJob).with(delivery.id)
      expect(delivery.reload).to be_pending
      expect(delivery).to have_attributes(attempts: 1, response_code: 500, last_error: "Responded 500")

      delivery.update!(attempts: WebhookDelivery::MAX_ATTEMPTS - 1)
      clear_enqueued_jobs
      expect { WebhookDeliveryJob.perform_now(delivery.id) }.not_to have_enqueued_job(WebhookDeliveryJob)
      expect(delivery.reload).to be_failed
    end

    it "records a timeout as a failure rather than raising" do
      stub_request(:post, "https://hooks.example.com/attend").to_timeout

      WebhookDeliveryJob.perform_now(delivery.id)

      expect(delivery.reload.last_error).to include("Timed out")
    end

    it "won't post to an address that has turned private since it was saved" do
      delivery
      allow(Resolv).to receive(:getaddresses).and_return([ "10.0.0.5" ])

      WebhookDeliveryJob.perform_now(delivery.id)

      expect(delivery.reload.last_error).to eq("URL is not a public https address")
      expect(a_request(:post, "https://hooks.example.com/attend")).not_to have_been_made
    end
  end

  describe PurgeWebhookDeliveriesJob do
    it "removes deliveries past their retention and long-expired registration tokens" do
      endpoint = endpoint_for(event)
      old = Webhooks::TestEvent.deliver_later(endpoint)
      old.update_columns(created_at: (WebhookDelivery::RETENTION + 1.day).ago)
      recent = Webhooks::TestEvent.deliver_later(endpoint)
      registration = create(:participant_event, event: event)
      stale = RegistrationToken.generate_for(registration, user: create(:user))
      stale.update_columns(expires_at: 2.weeks.ago)
      live = RegistrationToken.generate_for(registration, user: create(:user))

      described_class.perform_now

      expect(WebhookDelivery.where(id: [ old.id, recent.id ]).pluck(:id)).to eq([ recent.id ])
      expect(RegistrationToken.where(id: [ stale.id, live.id ]).pluck(:id)).to eq([ live.id ])
    end
  end
end
