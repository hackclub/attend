# The button on the "This link has expired" page. The old link never opens the
# portal again; pressing the button emails a new one to the address on file for
# that guardian. It's a POST behind a button because mail scanners and link
# previews open links too, and must not set off an email.
class GuardianFreshLinksController < ApplicationController
  skip_before_action :set_current_attributes

  # How often one registration's guardian can be sent a link this way.
  RESEND_INTERVAL = 1.hour

  # The answer is the same whatever happened, and names nobody.
  SENT_NOTICE = "If this portal is still open, we've sent a fresh link to the contact details we hold for you. It can take a few minutes to arrive.".freeze

  rate_limit to: 5, within: 15.minutes, only: :create,
             with: -> { redirect_to guardian_portal_center_path, alert: "Too many links requested. Please wait a few minutes and try again." }

  def create
    link = GuardianParticipantEvent.find_by_expired_token(params[:token])
    GuardianMailer.fresh_link(guardian_participant_event: link).deliver_later if link && sendable?(link)

    redirect_to guardian_portal_center_path, notice: SENT_NOTICE
  end

  private

  def sendable?(link)
    registration = link.participant_event
    return false if registration.withdrawn? || registration.rejected?
    return false if registration.event.emails_paused? || registration.event.guardian_invites_locked?

    Rails.cache.write("guardian_fresh_link/#{link.id}", true, unless_exist: true, expires_in: RESEND_INTERVAL)
  end
end
