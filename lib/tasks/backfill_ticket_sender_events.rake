namespace :backfill do
  # Takes older unlinked tickets out of the shared support queue when we know
  # their sender. Linked ones are filled in too, so they don't land in that
  # queue if they are unlinked or their event is deleted. Goes by every event
  # that person is registered for, since the ones that were current when they
  # wrote in aren't recorded.
  desc "Fill in sender_event_ids on older support tickets (idempotent)"
  task ticket_sender_events: :environment do
    filled = 0

    Ticket.where(sender_event_ids: []).find_each do |ticket|
      ids = Ticket.registrations_for(ticket.phone_number).distinct.pluck(:event_id)
      next if ids.empty?

      ticket.update_columns(sender_event_ids: ids)
      filled += 1
    end

    puts "Done. Filled in #{filled} tickets."
  end
end
