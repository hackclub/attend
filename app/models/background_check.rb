# A background check Hack Club ran on someone who works its events. The check
# itself happens with the provider (Checkr, usually); a global admin records
# the outcome here so it sits with the rest of what we hold about the person.
#
# A record only: nothing about a check decides who can work an event, and
# only global admins ever see one. The note is encrypted.
class BackgroundCheck < ApplicationRecord
  self.implicit_order_column = "created_at"

  PROVIDERS = { "checkr" => "Checkr", "other" => "Another provider" }.freeze
  STATUSES = {
    "in_progress" => "In progress",
    "clear" => "Clear",
    "consider" => "Needs review",
    "canceled" => "Canceled"
  }.freeze
  # How long before a check runs out to start saying so.
  EXPIRING_WITHIN = 60.days

  has_paper_trail skip: [ :note ]

  belongs_to :user
  belongs_to :recorded_by, class_name: "User", optional: true

  encrypts :note

  enum :provider, PROVIDERS.keys.index_by(&:itself), prefix: :provider, validate: true
  enum :status, STATUSES.keys.index_by(&:itself), prefix: :status, validate: true

  normalizes :package, :external_reference, :note, with: ->(value) { value.to_s.strip.presence }

  validates :package, :external_reference, length: { maximum: 255 }
  validates :note, length: { maximum: 5000 }
  validates :completed_on, presence: true, if: -> { status_clear? || status_consider? }
  validates :expires_on, comparison: { greater_than: :completed_on }, if: -> { expires_on && completed_on }

  scope :newest_first, -> { order(Arel.sql("COALESCE(completed_on, created_at::date) DESC"), created_at: :desc) }

  # The most recent check for each of these people, keyed by user id.
  def self.latest_for(user_ids)
    where(user_id: user_ids).newest_first.group_by(&:user_id).transform_values(&:first)
  end

  def expired?
    status_clear? && expires_on.present? && expires_on < Date.current
  end

  def expiring?
    status_clear? && expires_on.present? && !expired? && expires_on <= Date.current + EXPIRING_WITHIN
  end

  # The status, with the passing of time taken into account.
  def state
    return "expired" if expired?
    return "expiring" if expiring?

    status
  end

  def provider_label
    PROVIDERS[provider]
  end
end
