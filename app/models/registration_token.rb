# A short-lived credential for one registration, held by one participant.
#
# An event that runs its own registration site signs the participant in with
# Hack Club Auth, then its server trades that sign-in (plus the event's API
# key) for one of these: see Api::V1::RegistrationSessionsController. The
# token reaches that participant's registration for that event and nothing
# else, so it is safe to hand to their browser.
#
# purpose "api" is the bearer token for /api/v1/registration. purpose
# "signing" is the single link to the hosted signing page
# (RegistrationSigningController), which is where documents are signed.
class RegistrationToken < ApplicationRecord
  self.implicit_order_column = "created_at"

  include LastUsedTracking

  API_TTL = 2.hours
  SIGNING_TTL = 1.hour
  # Tells an Attend registration token apart from the other kinds at a
  # glance, and lets secret scanners recognise one.
  TOKEN_PREFIX = "attr_".freeze

  belongs_to :participant_event
  belongs_to :user

  enum :purpose, { api: "api", signing: "signing" }, validate: true

  validates :token_digest, presence: true, uniqueness: true
  validates :expires_at, presence: true

  scope :active, -> { where(revoked_at: nil).where("expires_at > ?", Time.current) }

  # The raw token, available only on the instance that generated it.
  attr_accessor :token

  def self.generate_for(participant_event, user:, purpose: :api, return_url: nil, issued_by: nil)
    token = "#{TOKEN_PREFIX}#{SecureRandom.urlsafe_base64(32)}"
    record = create!(
      participant_event: participant_event,
      user: user,
      purpose: purpose,
      return_url: return_url,
      token_digest: Digest::SHA256.hexdigest(token),
      expires_at: (purpose.to_s == "signing" ? SIGNING_TTL : API_TTL).from_now,
      event_api_token_id: (issued_by.id if issued_by.is_a?(EventApiToken)),
      series_api_token_id: (issued_by.id if issued_by.is_a?(SeriesApiToken))
    )
    record.token = token
    record
  end

  def self.find_by_token(token, purpose: :api)
    return nil if token.blank?

    active.where(purpose: purpose).find_by(token_digest: Digest::SHA256.hexdigest(token.to_s))
  end

  def event = participant_event.event

  def revoke!
    update!(revoked_at: Time.current)
  end
end
