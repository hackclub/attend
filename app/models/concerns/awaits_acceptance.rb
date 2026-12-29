# A place at an event or on a series' team that somebody else gave this person by
# typing their email. The place works straight away, but until they confirm it
# (StaffProfilesController) the event sees only that email, or anyone's name,
# phone number and training could be read by adding them.
module AwaitsAcceptance
  extend ActiveSupport::Concern

  included do
    scope :unconfirmed, -> { where(pending_acceptance: true) }
  end
end
