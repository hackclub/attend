class ApplicationMailer < ActionMailer::Base
  default from: "Hack Club <team@hackclub.com>"
  layout "mailer"

  helper MailerHelper

  after_action :set_delivery_metadata
  after_action :hold_mail_for_paused_event

  private

  # Every mailer that sends for an event sets @event, so this one check covers
  # them all. The message is still built (and EmailLogObserver skips it, as it
  # skips anything with deliveries off); it just never leaves.
  def hold_mail_for_paused_event
    return unless @event.respond_to?(:emails_paused?) && @event.emails_paused?

    message.perform_deliveries = false
    Rails.logger.info("[ApplicationMailer] dropped #{self.class.name}##{action_name} for event #{@event.id}: email is paused")
  end

  def set_delivery_metadata
    message.instance_variable_set(:@_emailable, @emailable)
    message.instance_variable_set(:@_event, @event)
    message.instance_variable_set(:@_mailer_action, action_name)
  end
end
