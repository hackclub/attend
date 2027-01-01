module Webhooks
  # How a delivery proves it came from Attend.
  #
  # The header is `t=<unix seconds>,v1=<hex HMAC-SHA256>`, where the HMAC is
  # taken over "<t>.<raw request body>" with the endpoint's secret. Signing
  # the timestamp along with the body lets a receiver refuse an old delivery
  # someone has captured and is replaying.
  module Signature
    HEADER = "Attend-Signature".freeze

    module_function

    def header(secret:, body:, timestamp: Time.current.to_i)
      "t=#{timestamp},v1=#{digest(secret: secret, body: body, timestamp: timestamp)}"
    end

    def digest(secret:, body:, timestamp:)
      OpenSSL::HMAC.hexdigest("SHA256", secret, "#{timestamp}.#{body}")
    end
  end
end
