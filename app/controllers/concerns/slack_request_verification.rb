# Checks Slack's signature on an incoming request (events and interactivity
# alike: both sign the raw body with the app's signing secret) and refuses
# anything unsigned, mis-signed, or more than five minutes old.
module SlackRequestVerification
  extend ActiveSupport::Concern

  MAX_REQUEST_AGE = 5.minutes

  private

  def verify_slack_request
    signing_secret = Rails.application.credentials.dig(:slack, :signing_secret)
    return head :unauthorized if signing_secret.blank?

    timestamp = request.headers["X-Slack-Request-Timestamp"]
    signature = request.headers["X-Slack-Signature"]

    return head :unauthorized if timestamp.blank? || signature.blank?
    return head :unauthorized if (Time.now.to_i - timestamp.to_i).abs > MAX_REQUEST_AGE

    body = request.raw_post
    sig_basestring = "v0:#{timestamp}:#{body}"
    my_signature = "v0=" + OpenSSL::HMAC.hexdigest("SHA256", signing_secret, sig_basestring)

    head :unauthorized unless ActiveSupport::SecurityUtils.secure_compare(my_signature, signature)
  end
end
