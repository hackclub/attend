# Sends one webhook delivery, and schedules the next try if it didn't land.
#
# Retries are scheduled by hand rather than with retry_on so each attempt is
# recorded on the delivery row, which is the log organisers read.
class WebhookDeliveryJob < ApplicationJob
  queue_as :default

  # Waits before attempts 2 to 8: about a day and a half in all.
  BACKOFF = [ 30.seconds, 2.minutes, 10.minutes, 1.hour, 3.hours, 8.hours, 24.hours ].freeze

  def perform(delivery_id)
    delivery = WebhookDelivery.find_by(id: delivery_id)
    return if delivery.nil? || delivery.delivered? || delivery.failed?

    # Switched off since this was queued. Left pending, so it shows in the
    # log as never sent rather than vanishing.
    return unless delivery.webhook_endpoint.enabled?

    outcome = Webhooks::Deliverer.new(delivery).call
    return if outcome.success? || !delivery.retryable?

    self.class.set(wait: BACKOFF.fetch(delivery.attempts - 1, BACKOFF.last)).perform_later(delivery.id)
  end
end
