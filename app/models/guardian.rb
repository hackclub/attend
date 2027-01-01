class Guardian < ApplicationRecord
  include EmailDeliverability
  include NormalizesPhoneNumbers
  include TrigramSearchable

  # Backed by index_guardians_on_search_document; see TrigramSearchable.
  trigram_searchable :legal_first_name, :legal_last_name, :email

  has_paper_trail

  self.implicit_order_column = "created_at"

  encrypts :phone, deterministic: true
  encrypts :address_line_1, :address_line_2, :city, :state, :postal_code, :country

  belongs_to :user, optional: true
  belongs_to :person, optional: true
  has_many :guardian_participant_events, dependent: :destroy
  has_many :participant_events, through: :guardian_participant_events
  has_many :participants, through: :participant_events, source: :participant

  validates :legal_first_name, presence: true
  validates :legal_last_name, presence: true
  validates :email, presence: true, format: { with: URI::MailTo::EMAIL_REGEXP }
  validates :phone, e164_phone: true, allow_blank: true
  # A guardian who shares the participant's address gets the participant's
  # invite links, waiver copies and portal codes -- and a minor can sign their
  # own consent by reading their "guardian's" mail. Only checked when the email
  # actually changes, so pre-existing rows can still be edited otherwise.
  validate :email_differs_from_participants, if: :will_save_change_to_email?
  validate :phone_differs_from_participants, if: :will_save_change_to_phone?

  # A new number has to be confirmed again before it opens anything (see
  # GuardianParticipantEvent.opened_by_phone).
  after_update :clear_phone_confirmations, if: :saved_change_to_phone?

  # Stored stripped and downcased; see the note on Participant.
  normalizes :email, with: EmailAddress::NORMALIZER

  normalizes_phone_number :phone

  # Guardians linked to this event's registrations and to no other event's.
  # Staff who type a guardian's email prove nothing about that guardian, so
  # they may only reuse (and rewrite) a row that belongs to their own event;
  # for anyone already on file elsewhere they get a row of their own.
  scope :only_on_event, ->(event) {
    links = GuardianParticipantEvent.joins(:participant_event)
    where(id: links.where(participant_events: { event_id: event.id }).select(:guardian_id))
      .where.not(id: links.where.not(participant_events: { event_id: event.id }).select(:guardian_id))
  }

  def events_other_than(event)
    Event.where(id: participant_events.select(:event_id)).where.not(id: event.id)
  end

  def full_name
    "#{legal_first_name} #{legal_last_name}"
  end

  # One row serves every registration that names this guardian. Whether any
  # besides this one do, so its details aren't this participant's alone.
  def linked_outside?(participant_event)
    return false unless persisted?

    guardian_participant_events.where.not(participant_event_id: participant_event.id).exists?
  end

  private

  def email_differs_from_participants
    return if email.blank? || new_record?

    conflict = participants.where("LOWER(participants.email) = ?", email.strip.downcase).exists?
    return unless conflict

    errors.add(:email, "cannot be the same as the participant's email address")
  end

  def phone_differs_from_participants
    return if phone.blank? || new_record?
    return unless participants.where(phone: phone).exists?

    errors.add(:phone, "cannot be the same as the participant's phone number")
  end

  def clear_phone_confirmations
    guardian_participant_events.where.not(phone_confirmed_at: nil).update_all(phone_confirmed_at: nil)
  end
end
