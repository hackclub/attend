module Support
  # The support inbox spans events, so what's done to a ticket is audited under
  # the ticket's own event, or none, and not the event picked in the session,
  # whose admins may have nothing to do with it.
  module TicketAuditing
    private

    def audited_event
      @ticket&.event
    end
  end
end
