# The webhook delivery log names people, so it is only kept for a month.
class PurgeWebhookDeliveriesJob < ApplicationJob
  queue_as :default

  def perform
    WebhookDelivery.expired.in_batches(of: 1000).delete_all
    RegistrationToken.where(expires_at: ...1.week.ago).in_batches(of: 1000).delete_all
  end
end
