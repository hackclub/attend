require "net/http"

module Webhooks
  # Makes one attempt at one delivery and records how it went.
  class Deliverer
    TIMEOUT = 10
    USER_AGENT = "Attend-Webhooks/1.0".freeze

    Outcome = Data.define(:success, :code, :error) do
      def success? = success
    end

    def initialize(delivery)
      @delivery = delivery
      @endpoint = delivery.webhook_endpoint
    end

    def call
      outcome = attempt
      @delivery.attempts += 1
      @delivery.response_code = outcome.code
      @delivery.last_error = outcome.error&.truncate(250)

      if outcome.success?
        @delivery.update!(status: :delivered, delivered_at: Time.current)
        @endpoint.record_success!
      else
        @delivery.update!(status: @delivery.attempts >= WebhookDelivery::MAX_ATTEMPTS ? :failed : :pending)
        @endpoint.record_failure!
      end

      outcome
    end

    private

    def attempt
      uri = UrlGuard.parse(@endpoint.url)
      address = UrlGuard.safe_address_for(@endpoint.url)
      return Outcome.new(success: false, code: nil, error: "URL is not a public https address") unless uri && address

      body = JSON.generate(@delivery.payload)
      response = post(uri, address, body)
      code = response.code.to_i
      Outcome.new(success: code.between?(200, 299), code: code, error: (code.between?(200, 299) ? nil : "Responded #{code}"))
    rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout
      Outcome.new(success: false, code: nil, error: "Timed out after #{TIMEOUT} seconds")
    rescue SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Net::ProtocolError => e
      Outcome.new(success: false, code: nil, error: "#{e.class.name.demodulize}: #{e.message}")
    end

    # Connects to the address that was checked, not whatever the name
    # resolves to a moment later, and never follows a redirect.
    def post(uri, address, body)
      http = Net::HTTP.new(uri.host, uri.port)
      http.ipaddr = address
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = http.read_timeout = http.write_timeout = TIMEOUT

      request = Net::HTTP::Post.new(uri.request_uri.presence || "/")
      request["Content-Type"] = "application/json"
      request["User-Agent"] = USER_AGENT
      request["Attend-Event"] = @delivery.event_type
      request["Attend-Delivery"] = @delivery.id
      request[Signature::HEADER] = Signature.header(secret: @endpoint.secret, body: body)
      request.body = body

      http.request(request)
    end
  end
end
