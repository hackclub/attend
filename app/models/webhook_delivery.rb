# One event sent (or being sent) to one WebhookEndpoint. The row is the
# delivery log organisers see, and what WebhookDeliveryJob retries from.
class WebhookDelivery < ApplicationRecord
  self.implicit_order_column = "created_at"

  # How long the log is kept. Payloads name people, so they don't stay.
  RETENTION = 30.days
  MAX_ATTEMPTS = 8

  belongs_to :webhook_endpoint

  enum :status, { pending: "pending", delivered: "delivered", failed: "failed" }, validate: true

  validates :event_type, presence: true

  scope :recent, -> { order(created_at: :desc) }
  scope :expired, -> { where(created_at: ...RETENTION.ago) }

  def retryable?
    !delivered? && attempts < MAX_ATTEMPTS
  end
end
