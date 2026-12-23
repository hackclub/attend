# Sends an uploaded file from an action that has just checked who is asking,
# for the files whose Active Storage links are refused (see PrivateFileLinks).
module ServesPrivateFiles
  extend ActiveSupport::Concern

  HEIC_CONTENT_TYPES = %w[image/heic image/heif].freeze

  private

  def send_private_file(attachment, disposition: "inline")
    file = disposition == "inline" ? viewable_file(attachment) : attachment.blob

    no_store
    send_data file.download,
      filename: file.filename.to_s,
      type: file.content_type_for_serving,
      disposition: file.forced_disposition_for_serving || disposition
  rescue ActiveStorage::FileNotFoundError
    head :not_found
  end

  # HEIC photos (iPhone default) don't render in most browsers, so a JPEG copy
  # is sent instead, made the first time someone opens the file.
  def viewable_file(attachment)
    return attachment.blob unless attachment.content_type.in?(HEIC_CONTENT_TYPES)

    attachment.variant(format: :jpeg, resize_to_limit: [ 2000, 2000 ], saver: { quality: 85 }).processed
  rescue Vips::Error => e
    Rails.logger.warn("Private files: could not convert blob #{attachment.blob_id}, sending it as it is: #{e.message}")
    attachment.blob
  end
end
