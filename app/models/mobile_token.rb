class MobileToken < ApplicationRecord
  self.implicit_order_column = "created_at"

  include LastUsedTracking

  # Shorter expiry for apps handling minor PII data
  DEFAULT_EXPIRY = 14.days
  REFRESH_THRESHOLD = 3.days
  # Refreshing carries a sign-in on for this long, then the app has to go
  # through Hack Club Auth again.
  MAX_SIGN_IN_AGE = 90.days

  belongs_to :user

  validates :token_digest, presence: true, uniqueness: true
  validates :expires_at, presence: true

  scope :active, -> { where(revoked_at: nil).where("expires_at > ?", Time.current) }

  attr_accessor :token

  def self.generate_for(user, device_name: nil, expires_in: DEFAULT_EXPIRY, signed_in_at: Time.current)
    token = SecureRandom.urlsafe_base64(32)
    mobile_token = create!(
      user: user,
      token_digest: Digest::SHA256.hexdigest(token),
      device_name: device_name,
      expires_at: expires_in.from_now,
      signed_in_at: signed_in_at
    )
    mobile_token.token = token
    mobile_token
  end

  def self.find_by_token(token)
    return nil if token.blank?

    digest = Digest::SHA256.hexdigest(token)
    active.find_by(token_digest: digest)
  end

  def revoke!
    update!(revoked_at: Time.current)
  end

  def expired?
    expires_at < Time.current
  end

  def revoked?
    revoked_at.present?
  end

  def active?
    !expired? && !revoked?
  end

  def needs_refresh?
    refreshable? && expires_at < REFRESH_THRESHOLD.from_now
  end

  def refreshable?
    active? && (signed_in_at || created_at) > MAX_SIGN_IN_AGE.ago
  end

  def refresh!
    return nil unless refreshable?

    new_token = self.class.generate_for(user, device_name: device_name, signed_in_at: signed_in_at || created_at)
    revoke!
    new_token
  end
end
