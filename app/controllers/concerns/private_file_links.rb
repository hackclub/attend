# An Active Storage link works for anyone who has it, for as long as the file
# exists. That suits logos and photos in pages, but not the files here: they're
# sent by actions that check who is asking (see ServesPrivateFiles), and any
# Active Storage link to one, including those given out before, is a 404.
#
# Prepended to ActiveStorage::SetBlob, which every controller serving a blob
# includes. See config/initializers/active_storage_private_files.rb.
module PrivateFileLinks
  PRIVATE_ATTACHMENTS = [
    %w[Consent physical_uploads],
    %w[EventResource file],
    %w[ParticipantEvent um_proof],
    %w[IncidentReport attachments],
    %w[IncidentReportComment attachments],
    %w[TicketMessage media],
    %w[VisaLetterApplication letter_pdf],
    %w[Participant public_profile_photo]
  ].freeze

  private

  def set_blob
    super
    head :not_found if @blob && blob_attachments.intersect?(PRIVATE_ATTACHMENTS)
  end

  # A participant's photo may stay in the browser that loaded it, but not in a
  # shared cache in front of the app.
  def http_cache_forever(public: false, &block)
    super(public: public && blob_attachments.none? { |record_type, _name| record_type == "Participant" }, &block)
  end

  def blob_attachments
    @blob_attachments ||= ActiveStorage::Attachment.where(blob_id: @blob.id).pluck(:record_type, :name)
  end
end
