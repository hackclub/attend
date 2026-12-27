class EmergencyContact < ApplicationRecord
  include NormalizesPhoneNumbers
  has_paper_trail

  self.implicit_order_column = "created_at"

  # `phone` is encrypted deterministically so it can still be looked up by
  # equality if needed in the future (mirrors Participant). `name` is
  # non-deterministic since it is free-form and not queried by value.
  encrypts :name
  encrypts :phone, deterministic: true

  belongs_to :guardian_participant_event, optional: true
  belongs_to :participant_event, optional: true

  include SyncsRegistration
  syncs_registration cause: :data_changed

  # A contact given by a guardian counts towards their participant's
  # registration too. Looked up by id: the guardian link may be gone with it.
  def registration_ids_to_sync
    [ participant_event_id, GuardianParticipantEvent.where(id: guardian_participant_event_id).pick(:participant_event_id) ]
  end

  has_one :guardian, through: :guardian_participant_event

  validates :name, presence: true
  validates :phone, presence: true, e164_phone: true
  validate :linked_to_guardian_or_participant

  normalizes :email, with: EmailAddress::NORMALIZER

  normalizes_phone_number :phone

  scope :by_priority, -> { order(priority: :asc) }
  # The participant's own contacts and the ones their guardians gave.
  scope :for_registration, ->(participant_event) {
    left_joins(:guardian_participant_event).where(
      "emergency_contacts.participant_event_id = :pe_id OR guardian_participant_events.participant_event_id = :pe_id",
      pe_id: participant_event.id
    )
  }

  def participant
    participant_event&.participant || guardian_participant_event&.participant
  end

  # `name` is one free-form field, so the first word is the best we can do for a
  # first name. Roles that can't see contact details still get this much plus
  # the phone number, so they can call the contact during an incident.
  def first_name
    name.to_s.split.first.presence || name
  end

  private

  def linked_to_guardian_or_participant
    if guardian_participant_event_id.blank? && participant_event_id.blank?
      errors.add(:base, "Emergency contact must belong to a guardian or a participant.")
    end
  end
end
