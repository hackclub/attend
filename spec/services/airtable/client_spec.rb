require "rails_helper"

RSpec.describe Airtable::Client do
  subject(:client) { described_class.new(api_key: "key-test", base_id: "appTest") }

  let(:sync_url) { "https://api.airtable.com/v0/appTest/tblTest/sync/sncTest" }
  let(:records_url) { "https://api.airtable.com/v0/appTest/Participants" }

  before do
    # Skip the retry middleware's real backoff sleeps.
    allow_any_instance_of(Faraday::Retry::Middleware).to receive(:sleep)
  end

  describe "#post_sync_csv" do
    it "retries a gateway timeout and succeeds when Airtable recovers" do
      stub_request(:post, sync_url).to_return(
        { status: 504, body: "<html>504 Gateway Time-out</html>" },
        { status: 200, body: '{"success":true}' }
      )

      expect(client.post_sync_csv("tblTest", "sncTest", "a,b\n")).to eq("success" => true)
      expect(WebMock).to have_requested(:post, sync_url).twice
    end

    it "raises ServerError when the 5xx outlives the retries" do
      stub_request(:post, sync_url).to_return(status: 504, body: "<html>504 Gateway Time-out</html>")

      expect { client.post_sync_csv("tblTest", "sncTest", "a,b\n") }
        .to raise_error(Airtable::ServerError, /HTTP 504/)
      expect(WebMock).to have_requested(:post, sync_url).times(4)
    end

    it "URL-encodes the sync id so stray whitespace can't mangle the path" do
      stub_request(:post, "https://api.airtable.com/v0/appTest/tblTest/sync/sncTest%0A")
        .to_return(status: 200, body: '{"success":true}')

      expect(client.post_sync_csv("tblTest", "sncTest\n", "a,b\n")).to eq("success" => true)
    end
  end

  describe "#create_record" do
    it "does not retry a 5xx, because the record may already have been created" do
      stub_request(:post, records_url).to_return(status: 502, body: "")

      expect { client.create_record("Participants", { "Email" => "x@example.com" }) }
        .to raise_error(Airtable::ServerError, "Airtable server error")
      expect(WebMock).to have_requested(:post, records_url).once
    end
  end

  describe "rate limiting" do
    let(:list_url) { "https://api.airtable.com/v0/appTest/tblTest" }

    it "raises a 429 straight away instead of holding the job thread" do
      stub_request(:get, list_url).to_return(status: 429, body: '{"errors":[{"error":"RATE_LIMIT_REACHED"}]}')

      expect { client.list_records("tblTest") }.to raise_error(Airtable::RateLimitError)
      expect(WebMock).to have_requested(:get, list_url).once
    end

    it "tells a used-up monthly allowance apart from a burst limit" do
      stub_request(:get, list_url).to_return(status: 429, body: '{"errors":[{"error":"PUBLIC_API_BILLING_LIMIT_EXCEEDED"}]}')

      expect { client.list_records("tblTest") }.to raise_error(Airtable::QuotaExceededError)
    end
  end

  it "raises ConfigurationError when there's no API key" do
    expect { described_class.new(api_key: "", base_id: "appTest") }
      .to raise_error(Airtable::ConfigurationError, "Airtable API key is required")
  end

  describe ".for_event" do
    let(:event) { create(:event) }

    # Stands in for a deployment that has app-wide credentials.
    before do
      allow(Rails.application.credentials).to receive(:dig).and_call_original
      allow(Rails.application.credentials).to receive(:dig).with(:airtable, :api_key).and_return("shared-key")
      allow(Rails.application.credentials).to receive(:dig).with(:airtable, :base_id).and_return("appShared")
    end

    it "never uses the app-wide key on a base the event chose" do
      event.update!(airtable_base_id: "appElsewhere")

      expect { described_class.for_event(event) }.to raise_error(Airtable::ConfigurationError, /isn't connected/)
    end

    it "uses the app-wide key with the app-wide base for an event configured neither way" do
      request = stub_request(:get, "https://api.airtable.com/v0/appShared/Participants")
        .with(headers: { "Authorization" => "Bearer shared-key" }).to_return(status: 200, body: '{"records":[]}')

      described_class.for_event(event).list_records("Participants")

      expect(request).to have_been_requested
    end
  end

  it "refuses a base id that would change the request's path" do
    expect { described_class.new(api_key: "key-test", base_id: "appTest/tblOther?") }
      .to raise_error(Airtable::ConfigurationError, /should look like/)
  end

  it "raises ForbiddenError on a 403" do
    stub_request(:post, sync_url).to_return(status: 403, body: "")

    expect { client.post_sync_csv("tblTest", "sncTest", "a,b\n") }
      .to raise_error(Airtable::ForbiddenError, "Airtable denied access")
  end
end
