class MessageDelivery < ApplicationRecord
  self.implicit_order_column = "created_at"

  belongs_to :message
  belongs_to :participant_event, optional: true
  belongs_to :guardian, optional: true

  enum :status, {
    pending: "pending",
    sending: "sending",
    delivered: "delivered",
    failed: "failed"
  }

  validates :channel, presence: true
  validate :has_recipient

  scope :for_channel, ->(channel) { where(channel: channel) }
  scope :unread, -> { where(read_at: nil) }
  scope :read, -> { where.not(read_at: nil) }

  def read?
    read_at.present?
  end

  def mark_as_read!
    update!(read_at: Time.current) unless read?
  end

  delegate :event, to: :message

  # `catch_up?` (from the column) is true for deliveries created by
  # Message#send_to_new_recipients! rather than the original send.

  def recipient
    participant_event&.participant || guardian
  end

  def recipient_name
    recipient.try(:display_name) || recipient.try(:full_name) || recipient_email || "Unknown"
  end

  def recipient_identifier
    case channel
    when "slack"
      recipient_slack_id
    when "email"
      recipient_email
    when "sms"
      recipient_phone
    when "push"
      participant_event&.participant&.user&.email || "App"
    end
  end

  # Whether recipient_identifier is participant PII in the sense of
  # User#can_view_participant_pii?: any phone number, and any contact detail of
  # a guardian. A participant's own email, Slack ID or app login is not gated.
  def contact_restricted?
    channel == "sms" || guardian_id.present?
  end

  # The identifier and error message as a viewer may see them, where
  # `show_pii` is that viewer's User#can_view_participant_pii? for the event
  # (computed once by the caller, not per delivery). For a restricted delivery
  # without it there is no identifier, and the contact details are scrubbed out
  # of the error message, since providers echo the address back.
  def recipient_identifier_for(show_pii:)
    recipient_identifier if show_pii || !contact_restricted?
  end

  def error_message_for(show_pii:)
    return error_message if error_message.blank? || show_pii || !contact_restricted?

    [ recipient_email, recipient_phone, recipient_slack_id ].compact_blank.reduce(error_message) do |msg, value|
      msg.gsub(value, "[hidden]")
    end
  end

  private

  def has_recipient
    unless participant_event.present? || guardian.present?
      errors.add(:base, "must have a participant_event or guardian")
    end
  end
end
