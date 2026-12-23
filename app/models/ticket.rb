class Ticket < ApplicationRecord
  class MergedTicketError < StandardError; end

  include NormalizesPhoneNumbers

  has_paper_trail

  self.implicit_order_column = "created_at"

  SUBJECT_TYPES = %w[Participant Guardian].freeze

  belongs_to :event, optional: true
  belongs_to :subject, polymorphic: true, optional: true # one of SUBJECT_TYPES
  belongs_to :assigned_to, class_name: "User", optional: true
  belongs_to :created_by, class_name: "User", optional: true
  belongs_to :closed_by, class_name: "User", optional: true
  belongs_to :merged_into, class_name: "Ticket", optional: true
  belongs_to :merged_by, class_name: "User", optional: true

  has_many :ticket_messages, dependent: :destroy
  has_many :notes, dependent: :nullify
  has_many :merged_tickets, class_name: "Ticket", foreign_key: :merged_into_id,
           inverse_of: :merged_into, dependent: :nullify

  enum :status, {
    open: "open",
    closed: "closed"
  }

  enum :channel, {
    sms: "sms",
    whatsapp: "whatsapp",
    signal: "signal"
  }

  validates :phone_number, presence: true

  # Participant#phone and Guardian#phone are deterministically encrypted, so
  # subject matching is an exact-string comparison — both sides have to be
  # E.164 or an inbound message never links to the person who sent it.
  normalizes_phone_number :phone_number
  # Only checked when it changes, so a ticket saved with something else before
  # this rule can still be closed or replied to.
  validates :subject_type, inclusion: { in: SUBJECT_TYPES }, allow_nil: true, if: :subject_type_changed?
  validates :channel, presence: true
  validates :status, presence: true

  scope :recent_first, -> { order(last_message_at: :desc, created_at: :desc) }
  # Merged tickets are tombstones: their thread now lives on another ticket, so
  # they stay out of the inbox and out of inbound-message matching.
  scope :unmerged, -> { where(merged_into_id: nil) }

  # A row holding any other type reads as having no contact, so one bad link
  # can't take down every page that lists the ticket.
  def self.polymorphic_class_for(name)
    super if SUBJECT_TYPES.include?(name)
  end

  after_create_commit -> { SupportInboxChannel.announce(self, "created") }
  after_update_commit -> { SupportInboxChannel.announce(self, "updated") }

  def close!(user:)
    update!(status: :closed, closed_at: Time.current, closed_by: user)
  end

  def reopen!
    raise MergedTicketError, "This ticket was merged into ##{merged_into_id&.first(8)}" if merged?

    update!(status: :open, closed_at: nil, closed_by: nil)
  end

  def merged?
    merged_into_id.present?
  end

  # Where this ticket's thread actually lives now. Follows a chain of merges and
  # stops on itself if the data ever loops back around.
  def merge_root
    ticket = self
    seen = Set.new([ id ])

    while (parent = ticket.merged_into) && seen.add?(parent.id)
      ticket = parent
    end

    ticket
  end

  # WhatsApp only accepts freeform outbound messages within 24 hours of the
  # contact's last inbound message. After that Meta rejects anything that
  # isn't a pre-approved template, and Twilio reports error 63016.
  WHATSAPP_FREEFORM_WINDOW = 24.hours

  def whatsapp_window_expires_at
    return nil unless whatsapp?
    return nil if last_inbound_at.blank?

    last_inbound_at + WHATSAPP_FREEFORM_WINDOW
  end

  def whatsapp_window_open?
    expires_at = whatsapp_window_expires_at

    expires_at.present? && expires_at.future?
  end

  # True when a plain text reply would be rejected by WhatsApp.
  def freeform_reply_blocked?
    whatsapp? && !whatsapp_window_open?
  end

  # Every registration behind a phone number: the participant's own, and those
  # of the participants whose guardian has it.
  def self.registrations_for(phone)
    ParticipantEvent.where(participant_id: Participant.where(phone: phone).select(:id)).or(
      ParticipantEvent.where(id: GuardianParticipantEvent.where(guardian_id: Guardian.where(phone: phone).select(:id)).select(:participant_event_id))
    )
  end

  # The events whose staff a new conversation from this number goes to: the
  # current ones they, or the participants they're guardian to, have opened the
  # registration for or, failing that, every event we know them from. Empty
  # when we can't place them, which leaves the ticket in the shared queue.
  def self.sender_event_ids_for(phone)
    registrations = registrations_for(phone)
    current = registrations.active.where(event_id: Event.within_support_window.select(:id))
                           .includes(:registration_transitions).select(&:started_by_participant?)

    current.map(&:event_id).uniq.presence || registrations.distinct.pluck(:event_id)
  end

  # What a new ticket from this number starts out with. A single event is
  # linked outright; with several, staff of any of them can pick it up.
  def self.placement_for(phone)
    ids = sender_event_ids_for(phone)
    { sender_event_ids: ids, event_id: (ids.first if ids.one?) }
  end

  # Who wrote in, going by the phone number. A shared number can match several
  # people, so someone at the events the ticket went to comes first.
  def matching_subject
    contacts = matching_participants.to_a + matching_guardians.to_a
    contacts.find { |c| c.participant_events.any? { |pe| sender_event_ids.include?(pe.event_id) } } || contacts.first
  end

  # The contacts whose details this user may see on a ticket, by subject type.
  # A ticket can reach staff of events its contact isn't registered for, such
  # as from the shared queue; they see the thread, not who it is.
  def self.contacts_visible_to(user)
    return { "Participant" => Participant.all, "Guardian" => Guardian.all } if user.global_admin?

    registrations = ParticipantEvent.where(event_id: user.support_staff_event_ids)
    {
      "Participant" => Participant.where(id: registrations.select(:participant_id)),
      "Guardian" => Guardian.where(id: GuardianParticipantEvent.where(participant_event_id: registrations.select(:id)).select(:guardian_id))
    }
  end

  def contact_visible_to?(user)
    return true if subject.nil?

    self.class.contacts_visible_to(user).fetch(subject_type).exists?(id: subject_id)
  end

  # What to call someone working tickets: only their email unless one of
  # the viewer's own events may name them (see Event#worker_hidden_from?).
  def self.worker_name_for(worker, viewer, event_ids: viewer.support_staff_event_ids)
    return worker.display_name_or_fallback if viewer.global_admin?

    events = viewer.support_staff_events.select { |event| event_ids.include?(event.id) }
    events.all? { |event| event.worker_hidden_from?(worker, viewer) } ? worker.email : worker.display_name_or_fallback
  end

  # Goes by the ticket's event or, before it has one, the sender's events. In
  # the shared queue there are neither, so any event the viewer staffs counts.
  def assignee_name_for(viewer)
    return unless assigned_to

    event_ids = [ event_id ].compact.presence || sender_event_ids.presence || viewer.support_staff_event_ids
    self.class.worker_name_for(assigned_to, viewer, event_ids: event_ids)
  end

  # The assignee, unless they can't open this ticket: their role may have ended,
  # or the ticket may have moved to another event, since it was assigned.
  def notifiable_assignee
    assigned_to if assigned_to && TicketPolicy.new(assigned_to, self).show?
  end

  def matching_participants
    Participant.where(phone: phone_number).includes(:participant_events, :events)
  end

  def matching_guardians
    Guardian.where(phone: phone_number).includes(:guardian_participant_events, :participant_events, :participants)
  end

  def all_linked_participants
    participants = matching_participants.to_a

    matching_guardians.find_each do |guardian|
      guardian.participants.each do |participant|
        participants << participant unless participants.include?(participant)
      end
    end

    participants.uniq
  end

  def linked_participants_for_event
    return [] unless event

    participants = matching_participants.joins(:participant_events)
                                        .where(participant_events: { event_id: event_id })
                                        .distinct.to_a

    matching_guardians.includes(guardian_participant_events: [ :participant, :participant_event ]).find_each do |guardian|
      guardian.guardian_participant_events.joins(:participant_event).where(participant_events: { event_id: event_id }).each do |gpe|
        participants << gpe.participant unless participants.include?(gpe.participant)
      end
    end

    participants.uniq
  end
end
