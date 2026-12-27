module Webhooks
  # A delivery that says nothing happened, for checking a receiver.
  module TestEvent
    TYPE = "webhook.test".freeze

    module_function

    def deliver_later(endpoint)
      event = endpoint.event
      delivery = endpoint.webhook_deliveries.create!(
        event_type: TYPE,
        payload: {
          id: SecureRandom.uuid,
          type: TYPE,
          created_at: Time.current.utc.iso8601,
          event: { id: event.id, slug: event.slug }
        }
      )
      WebhookDeliveryJob.perform_later(delivery.id)
      delivery
    end
  end
end
