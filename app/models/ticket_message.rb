class TicketMessage < ApplicationRecord
  has_paper_trail

  self.implicit_order_column = "created_at"

  encrypts :body

  has_many_attached :media

  belongs_to :ticket
  belongs_to :user, optional: true
  # Set when this message arrived on another ticket that was later merged in.
  belongs_to :merged_from_ticket, class_name: "Ticket", optional: true

  enum :direction, {
    inbound: "inbound",
    outbound: "outbound"
  }

  enum :channel, {
    sms: "sms",
    whatsapp: "whatsapp",
    signal: "signal"
  }

  validates :direction, presence: true
  validates :channel, presence: true
  validates :body, presence: true

  # Leaves out automated texts that aren't for support staff to read. They are
  # no longer added to tickets, but older threads can still hold some.
  scope :for_support, -> {
    where.not("ticket_messages.automated AND COALESCE(ticket_messages.raw_payload->>'source', '') IN (?)",
              AutomatedSmsLog::KEPT_FROM_SUPPORT_SOURCES)
  }

  # Short label for where an automated message came from (e.g. "Broadcast
  # message"), stored when the message is recorded.
  def automated_source
    raw_payload&.dig("source")
  end

  def kept_from_support?
    automated? && AutomatedSmsLog::KEPT_FROM_SUPPORT_SOURCES.include?(automated_source)
  end

  after_create_commit :broadcast_message
  after_create_commit :notify_assigned_user, if: :inbound?
  after_create_commit :notify_assigned_user_by_sms, if: :inbound?
  after_update_commit :broadcast_status_update, if: :saved_change_to_twilio_status?

  private

  def broadcast_message
    Rails.logger.info("[TicketMessage] Broadcasting to ticket #{ticket.id}, :messages -> target: ticket_#{ticket.id}_messages")

    broadcast_append_to(
      ticket,
      :messages,
      target: "ticket_#{ticket.id}_messages",
      partial: "support/tickets/message",
      locals: { message: self }
    )

    SupportInboxChannel.announce(ticket.reload, "updated")
  end

  def broadcast_status_update
    return if kept_from_support?

    broadcast_replace_to(
      ticket,
      :messages,
      target: "ticket_message_#{id}",
      partial: "support/tickets/message",
      locals: { message: self }
    )
  end

  def notify_assigned_user_by_sms
    return unless ticket.assigned_to.present?

    SendSupportTicketSmsNotificationJob.perform_later(id, "assigned_reply")
  end

  def notify_assigned_user
    return unless (assignee = ticket.notifiable_assignee)

    broadcast_append_to(
      "user_#{assignee.id}_notifications",
      target: "user_notifications",
      partial: "support/tickets/notification",
      locals: { ticket: ticket }
    )
  end
end
