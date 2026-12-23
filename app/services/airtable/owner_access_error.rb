module Airtable
  # The account the event syncs to belongs to someone who can no longer manage
  # its integrations, or to nobody we know of (Event#airtable_sync_owner).
  class OwnerAccessError < ConfigurationError
    def initialize(message = "The Airtable account this event syncs to belongs to someone who no longer manages its integrations. Reconnect Airtable or save a new token.")
      super
    end
  end
end
