# The events a ticket's sender was known from when they wrote in. Existing rows
# start empty, which keeps them in the shared queue until
# `rails backfill:ticket_sender_events` has run.
class AddSenderEventIdsToTickets < ActiveRecord::Migration[8.1]
  def change
    add_column :tickets, :sender_event_ids, :uuid, array: true, default: [], null: false
  end
end
