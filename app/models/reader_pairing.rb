# One attempt by a reader to pair itself, the way a TV signs in (the shape of
# the OAuth device flow, RFC 8628). A reader has no keyboard, so it asks for a
# pairing and gets two things: a secret it keeps and polls with (the device
# code) and a short code it shows on its screen (the user code). A staff
# member types or scans the short code, picks the event and scan point, and
# approves. The reader's next poll collects its token, once.
#
# Only digests of the device code and of the token are stored.
class ReaderPairing < ApplicationRecord
  self.implicit_order_column = "created_at"

  EXPIRES_IN = 15.minutes
  # How often the reader is told to poll, in seconds, and the gap below which
  # a poll is refused as too fast. The gap is shorter than the interval so a
  # reader keeping to it is never refused over a little jitter.
  POLL_INTERVAL = 3
  MINIMUM_POLL_GAP = 2.seconds
  # An approval right at the deadline can still be collected for this long.
  COLLECTION_GRACE = 2.minutes

  # Read off a small screen and typed on a phone, so nothing that looks like
  # something else: no 0 or O, 1, I or L, 5 or S, 8 or B, Z, U or V.
  USER_CODE_ALPHABET = "ACDEFGHJKMNPQRTWXY234679".chars.freeze
  USER_CODE_LENGTH = 8

  belongs_to :reader, optional: true

  validates :device_code_digest, presence: true, uniqueness: true
  validates :user_code, presence: true, uniqueness: true
  validates :expires_at, presence: true

  # The raw device code, readable once: right after start!.
  attr_accessor :device_code

  # The reader polled sooner than it was told to.
  class TooFast < StandardError; end

  # Approving a pairing that expired, was refused or was already approved.
  class NotPending < StandardError
    def initialize(msg = "This pairing code has expired or was already used. Ask the reader for a new one.")
      super
    end
  end

  class << self
    # Starts a pairing for a reader that asked for one. What it says about
    # itself is shown to the staff member who approves it, and not trusted.
    def start!(hardware: nil, serial: nil, firmware_version: nil)
      sweep
      device_code = SecureRandom.urlsafe_base64(32)
      attempts = 0

      begin
        pairing = create!(
          device_code_digest: digest(device_code),
          user_code: generate_user_code,
          hardware: Reader.reported_string(hardware),
          serial: Reader.reported_string(serial),
          firmware_version: Reader.reported_string(firmware_version),
          expires_at: EXPIRES_IN.from_now
        )
      rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid
        # A short code already in use. They are random, so trying again finds a free one.
        attempts += 1
        retry if attempts < 5
        raise
      end

      pairing.device_code = device_code
      pairing
    end

    def find_by_device_code(device_code)
      return nil if device_code.blank?

      find_by(device_code_digest: digest(device_code.to_s))
    end

    # The pairing a short code names, however it was typed: any case, with or
    # without its hyphen.
    def find_by_user_code(user_code)
      normalized = normalize_user_code(user_code)
      return nil if normalized.length != USER_CODE_LENGTH

      find_by(user_code: normalized)
    end

    def normalize_user_code(user_code)
      user_code.to_s.upcase.gsub(/[^A-Z0-9]/, "")
    end

    private

    def digest(value)
      Digest::SHA256.hexdigest(value)
    end

    def generate_user_code
      Array.new(USER_CODE_LENGTH) { USER_CODE_ALPHABET[SecureRandom.random_number(USER_CODE_ALPHABET.size)] }.join
    end

    # Finished pairings are no use to anyone and hold a short code that
    # should be free to hand out again.
    def sweep
      where(expires_at: ...1.day.ago).delete_all
    end
  end

  # "KQ7M-2XWP": how the code is shown and printed in the QR code's URL.
  def formatted_user_code
    user_code.scan(/.{1,4}/).join("-")
  end

  def expired?
    expires_at <= Time.current
  end

  def approved?
    approved_at.present?
  end

  def denied?
    denied_at.present?
  end

  def collected?
    collected_at.present?
  end

  # Still waiting for a staff member, so it can be approved or refused.
  def pending?
    !approved? && !denied? && !expired?
  end

  def expires_in
    [ (expires_at - Time.current).ceil, 0 ].max
  end

  # A staff member's yes. Creates the reader under their name; the reader
  # itself learns of it at its next poll. Returns the reader, which carries
  # errors and is not saved when what they chose can't be used.
  def approve!(user:, event:, name:, scan_context_id: nil, settings: nil)
    with_lock do
      raise NotPending unless pending?

      now = Time.current
      new_reader = Reader.new(
        event: event, paired_by: user, operator: user, paired_at: now,
        hardware: hardware, serial: serial, firmware_version: firmware_version
      )
      changes = { name: name, scan_context_id: scan_context_id }
      changes[:settings] = settings if settings.present?

      if new_reader.update_by(user, changes)
        update!(approved_at: now, reader: new_reader)
      end
      new_reader
    end
  end

  # A staff member's no: this isn't a reader they know.
  def deny!
    with_lock do
      update!(denied_at: Time.current) if pending?
    end
  end

  # One poll from the reader. Returns :pending, or [ :paired, reader ] with
  # the reader's new token set on it, exactly once; :gone for a pairing that
  # will never produce a token (expired, refused, already collected, or its
  # reader unpaired before it collected). Raises TooFast for a reader polling
  # faster than it was told to.
  def poll!
    with_lock do
      if last_polled_at && last_polled_at > MINIMUM_POLL_GAP.ago
        raise TooFast
      end
      update_columns(last_polled_at: Time.current)

      next :gone if denied? || collected?

      if approved?
        next :gone if reader.nil? || reader.revoked? || collection_closed?

        reader.issue_token!
        update!(collected_at: Time.current)
        next [ :paired, reader ]
      end

      expired? ? :gone : :pending
    end
  end

  private

  def collection_closed?
    Time.current > [ expires_at, approved_at + COLLECTION_GRACE ].max
  end
end
