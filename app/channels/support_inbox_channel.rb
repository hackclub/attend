# Live updates for the support inbox. What travels on the shared stream is only
# which ticket changed; each subscription looks the ticket up, asks TicketPolicy
# about its own viewer as they stand now, and renders the row for them.
class SupportInboxChannel < ApplicationCable::Channel
  include Turbo::Streams::ActionHelper

  STREAM = "support_inbox".freeze

  def self.announce(ticket, change)
    payload = { ticket_id: ticket.id, change: change }
    payload[:previous_event_id] = ticket.event_id_before_last_save if ticket.saved_change_to_event_id?

    ActionCable.server.broadcast(STREAM, payload)
  end

  # `rows: "false"` leaves the list alone and only sends new-ticket
  # notifications, for an inbox with a filter applied.
  def subscribed
    return reject unless TicketPolicy.new(viewer, Ticket).index?

    stream_from(STREAM, coder: ActiveSupport::JSON) { |payload| deliver(payload) }
  end

  private

  def deliver(payload)
    ticket = Ticket.find_by(id: payload["ticket_id"])
    user = viewer
    return unless ticket && user

    if TicketPolicy.new(user, ticket).show?
      return remove_row(ticket) if ticket.merged?

      payload["change"] == "created" ? add_ticket(ticket, user) : update_row(ticket, user)
    elsif payload.key?("previous_event_id") &&
        TicketPolicy.new(user, Ticket.new(event_id: payload["previous_event_id"], sender_event_ids: ticket.sender_event_ids)).show?
      remove_row(ticket)
    end
  end

  # Read again each time: a connection can outlive the roles it was opened with.
  def viewer
    User.find_by(id: current_user.id)
  end

  def add_ticket(ticket, user)
    transmit turbo_stream_action_tag(:prepend, target: "tickets", template: row(ticket, user)) if rows?
    transmit turbo_stream_action_tag(:append, target: "ticket_notifications", template: render("notification", ticket: ticket))
  end

  def update_row(ticket, user)
    transmit turbo_stream_action_tag(:replace, target: ticket, template: row(ticket, user)) if rows?
  end

  def remove_row(ticket)
    transmit turbo_stream_action_tag(:remove, target: ticket) if rows?
  end

  def rows?
    params[:rows] != "false"
  end

  def row(ticket, user)
    render("ticket_row", ticket: ticket, show_contact: ticket.contact_visible_to?(user),
                         assignee_name: ticket.assignee_name_for(user))
  end

  def render(partial, **locals)
    ApplicationController.render(partial: "support/tickets/#{partial}", formats: [ :html ], locals: locals)
  end
end
