# How a check-in reader (Reader) is written as JSON: once for the device
# itself, once for the staff managing it.
module ReaderSerialization
  extend ActiveSupport::Concern

  private

  # What the reader is told about itself, in the answer to its heartbeat and
  # when it collects its token. Its whole configuration: the device holds
  # none of its own.
  def reader_device_json(reader)
    event = reader.event
    scan_context = reader.scan_context

    {
      id: reader.id,
      name: reader.name,
      event: {
        id: event.id,
        name: event.name,
        slug: event.slug,
        timezone: event.timezone_identifier
      },
      # Null when the scan point was deleted: the reader waits for a new one.
      scan_context: scan_context && {
        id: scan_context.id,
        name: scan_context.name,
        checks_in: scan_context.checks_in
      },
      settings: reader.device_settings,
      # "suspended" when the reader's scans would be refused (see
      # Reader#suspension_reason), with why in status_message.
      status: reader.suspended? ? "suspended" : "active",
      status_message: reader.suspension_reason
    }
  end

  # A reader as staff see it, in the app's reader monitor.
  def reader_staff_json(reader)
    scan_context = reader.scan_context

    {
      id: reader.id,
      name: reader.name,
      event_id: reader.event_id,
      scan_context: scan_context && {
        id: scan_context.id,
        name: scan_context.name,
        checks_in: scan_context.checks_in
      },
      # Only the keys staff have set; the device keeps its default for the rest.
      settings: reader.settings.slice(*Reader::SETTING_KEYS),
      hardware: reader.hardware,
      serial: reader.serial,
      firmware_version: reader.firmware_version,
      paired_at: reader.paired_at.iso8601,
      paired_by: reader_person_json(reader, reader.paired_by),
      # Whose name the reader's scans are recorded under.
      operator: reader_person_json(reader, reader.operator),
      status: reader.suspended? ? "suspended" : "active",
      status_message: reader.suspension_reason,
      online: reader.online?,
      last_seen_at: reader.last_seen_at&.iso8601,
      # As of last_seen_at.
      queued_scans: reader.queued_scans,
      nfc: reader.nfc_state,
      uptime_seconds: reader.uptime_seconds
    }
  end

  # Named as scans name whoever made them: by email only, until the person
  # has confirmed their place at the event (Event#worker_hidden_from?).
  def reader_person_json(reader, user)
    return nil unless user

    { id: user.id, name: reader.event.worker_hidden_from?(user, current_user) ? user.email : user.name }
  end
end
