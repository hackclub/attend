# Wording for the admin's check-in reader pages (Admin::ReadersController).
module ReadersHelper
  # Who made a scan, for staff. A reader's scans name the reader first and
  # then the person it scans for, so nobody reads the name as someone who
  # stood at the door.
  def scan_made_by(scan)
    return worker_name(scan.user) unless scan.reader

    "#{scan.reader.name} (reader, for #{worker_name(scan.user)})"
  end

  # A reader that still holds scans it couldn't send loses them when it is
  # unpaired or moved to another event: they were recorded for this one, and
  # Attend would refuse them. Said in the confirmation, before it happens.
  def reader_queued_scans_warning(reader)
    return unless reader.queued_scans?

    "It last reported #{pluralize(reader.queued_scans, "scan")} waiting to be sent " \
      "(#{reader.online? ? "just now" : "#{time_ago_in_words(reader.last_seen_at)} ago"}). " \
      "Let it send them first, or they will be refused."
  end

  def reader_unpair_confirmation(reader)
    [
      "Unpair #{reader.name}? Its token stops working at once, and the reader will show a pairing code again.",
      reader_queued_scans_warning(reader)
    ].compact.join("\n\n")
  end

  def reader_move_confirmation(reader)
    [
      "Move #{reader.name} to the other event? It will record its scans under your name there.",
      reader_queued_scans_warning(reader)
    ].compact.join("\n\n")
  end

  # The value a "Device default / On / Off" select shows for a setting.
  def reader_setting_choice(reader, key)
    value = reader.settings[key]
    value.nil? ? "" : value.to_s
  end
end
