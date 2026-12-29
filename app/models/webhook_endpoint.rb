# Somewhere an event wants to hear about its registrations: a URL Attend
# POSTs to whenever one changes status. Each delivery is signed with the
# endpoint's secret (see Webhooks::Signature) so the receiver can tell it
# came from Attend.
class WebhookEndpoint < ApplicationRecord
  self.implicit_order_column = "created_at"

  SECRET_PREFIX = "whsec_".freeze
  MAX_PER_EVENT = 5
  # An endpoint that keeps failing is switched off rather than retried
  # forever. Re-enabling it is a deliberate act in the dashboard or the API.
  DISABLE_AFTER_FAILURES = 20

  belongs_to :event
  belongs_to :user, optional: true
  has_many :webhook_deliveries, dependent: :delete_all

  encrypts :secret

  validates :url, presence: true, length: { maximum: 2000 }
  validates :description, length: { maximum: 200 }
  validate :url_is_public_https
  validate :event_has_room, on: :create

  before_validation :generate_secret, on: :create

  scope :enabled, -> { where(disabled_at: nil) }

  def enabled? = disabled_at.nil?

  def enable!
    update!(disabled_at: nil, disabled_reason: nil, consecutive_failures: 0)
  end

  def disable!(reason)
    update!(disabled_at: Time.current, disabled_reason: reason)
  end

  def record_success!
    update_columns(consecutive_failures: 0, last_success_at: Time.current, updated_at: Time.current)
  end

  def record_failure!
    increment!(:consecutive_failures)
    return unless enabled? && consecutive_failures >= DISABLE_AFTER_FAILURES

    disable!("Switched off after #{DISABLE_AFTER_FAILURES} deliveries in a row failed")
  end

  private

  def generate_secret
    self.secret ||= "#{SECRET_PREFIX}#{SecureRandom.urlsafe_base64(32)}"
  end

  def url_is_public_https
    return if url.blank?

    error = Webhooks::UrlGuard.problem_with(url)
    errors.add(:url, error) if error
  end

  def event_has_room
    return unless event && event.webhook_endpoints.count >= MAX_PER_EVENT

    errors.add(:base, "An event can have at most #{MAX_PER_EVENT} webhook endpoints")
  end
end
