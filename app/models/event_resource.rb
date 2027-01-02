# Reference material only. Unlike CustomDocument, these never affect registration.
class EventResource < ApplicationRecord
  self.implicit_order_column = "created_at"

  FILE_TYPES = %w[application/pdf image/jpeg image/png].freeze
  MAX_SIZE = 25.megabytes

  belongs_to :event
  has_one_attached :file
  encrypts :external_url

  normalizes :title, :external_url, with: ->(value) { value.strip.presence }
  validates :title, presence: true, length: { maximum: 150 }
  validates :external_url, length: { maximum: 2048 }
  validate :valid_source
  validate :valid_link, if: :external?

  scope :shared, -> { where.not(shared_at: nil) }

  def external?
    external_url.present?
  end

  def host
    URI.parse(external_url).host
  end

  private

  def valid_source
    if external?
      errors.add(:file, "cannot be combined with a link") if file.attached?
    elsif !file.attached?
      errors.add(:file, "is required. Choose a file or add a link.")
    elsif file.byte_size > MAX_SIZE
      errors.add(:file, "must be 25 MB or smaller")
    elsif !FILE_TYPES.include?(file.content_type) || !matches_file_type?
      errors.add(:file, "must be a PDF, JPEG or PNG")
    end
  end

  # Active Storage can fall back to the supplied name or MIME type when
  # identification fails. Check the bytes themselves for new uploads.
  def matches_file_type?
    upload = attachment_changes["file"]&.attachable
    return true unless upload

    io = upload.is_a?(Hash) ? upload.fetch(:io) : upload
    return false unless io.respond_to?(:rewind)

    io.rewind
    Marcel::MimeType.for(io) == file.content_type
  ensure
    io.rewind if io.respond_to?(:rewind)
  end

  def valid_link
    uri = URI.parse(external_url)
    return if uri.is_a?(URI::HTTPS) && uri.host.present? && uri.userinfo.nil?

    errors.add(:external_url, "must be an HTTPS link")
  rescue URI::InvalidURIError
    errors.add(:external_url, "must be an HTTPS link")
  end
end
