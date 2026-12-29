class Incident < ApplicationRecord
  include EventLocalTimes

  has_paper_trail skip: [ :summary, :details, :actions_taken ]

  self.implicit_order_column = "created_at"

  encrypts :summary, :details, :actions_taken

  belongs_to :event
  belongs_to :participant_event, optional: true
  belongs_to :reported_by, class_name: "User", foreign_key: "reported_by_user_id"

  has_one :participant, through: :participant_event

  event_local_times :occurred_at, flag: :times_in_event_zone

  # The links check themselves (they belong to this incident's event);
  # linked_people_on_event passes on what they say for a new incident.
  has_many :incident_participants, dependent: :destroy, validate: false
  has_many :participant_events, through: :incident_participants
  has_many :participants, through: :participant_events, source: :participant

  has_many :incident_helping_staff, dependent: :destroy, validate: false
  has_many :helping_staff, through: :incident_helping_staff, source: :user

  has_many :comments, class_name: "IncidentComment", dependent: :destroy

  # The confidential report filed with HQ when this incident is logged at S0
  # or S1 (IncidentHqFiling). HQ's thread stays on the report; the incident
  # only shows its status.
  has_one :hq_report, class_name: "IncidentReport", dependent: :nullify

  # What a fresh incident is visible to before the organizer adjusts it.
  DEFAULT_VISIBLE_TO_ROLES = %w[safeguarding_lead].freeze

  MEDICAL_NEEDS_PARTICIPANT = "Medical incidents must be linked to at least one participant".freeze

  has_many :medications, class_name: "IncidentMedication", dependent: :destroy
  accepts_nested_attributes_for :medications, allow_destroy: true, reject_if: :all_blank

  enum :category, { safeguarding: "safeguarding", medical: "medical", behavior: "behavior", other: "other" }
  enum :severity, IncidentLevel::ENUM
  enum :status, { open: "open", in_review: "in_review", closed: "closed" }

  validates :event_id, presence: true
  validates :reported_by_user_id, presence: true
  validates :category, presence: true
  validates :severity, presence: true
  validate :medical_incident_links, if: :medical?
  validate :linked_people_on_event
  before_validation { self.visible_to_roles = Array(visible_to_roles).reject(&:blank?) }

  # Medication rows only mean something on a medical incident marked as
  # dispensed; the form keeps hidden rows around, so drop them here.
  before_validation :discard_medications, unless: -> { medical? && medication_dispensed? }

  scope :open_incidents, -> { where(status: %w[open in_review]) }
  scope :for_roles, ->(roles) { where("visible_to_roles && ARRAY[?]::varchar[]", roles) }
  # What event staff holding `roles` can see: incidents shared with one of
  # those roles, plus the ones `user` reported. visible_to_staff? is the same
  # rule for a loaded record; keep the two in step.
  scope :visible_to_staff, ->(user, roles) { for_roles(roles).or(where(reported_by_user_id: user.id)) }

  def visible_to_staff?(user, roles)
    reported_by_user_id == user.id || shared_with_roles?(roles)
  end

  def shared_with_roles?(roles)
    (visible_to_roles & roles).any?
  end

  # assign_attributes for a saved incident. Its participant and staff links are
  # written as they are assigned, so one that isn't allowed raises there: this
  # keeps none of them, puts the reason on errors and returns false. The same
  # goes for taking the last participant off a medical incident.
  def assign_with_links(attributes)
    transaction do
      was_linked = participant_linked?
      assign_attributes(attributes)
      if medical? && was_linked && !participant_linked?
        errors.add(:base, MEDICAL_NEEDS_PARTICIPANT)
        raise ActiveRecord::RecordInvalid, self
      end
    end
    true
  rescue ActiveRecord::RecordInvalid => e
    association(:participant_events).reset
    association(:incident_participants).reset
    association(:helping_staff).reset
    association(:incident_helping_staff).reset
    e.record.errors.full_messages.each { |message| errors.add(:base, message) } unless e.record.equal?(self)
    false
  end

  def filed_with_hq?
    hq_report.present?
  end

  private

  def medical_incident_links
    errors.add(:base, MEDICAL_NEEDS_PARTICIPANT) if participant_link_due? && !participant_linked?
    errors.add(:base, "Medical incidents must be linked to at least one staff member") if helping_staff.empty?
    if medication_dispensed? && medications.reject(&:marked_for_destruction?).empty?
      errors.add(:base, "Add the medication that was dispensed")
    end
  end

  def participant_linked?
    participant_event_id.present? || !participant_events.empty?
  end

  # Read-only staff can log a medical incident but don't see who is registered,
  # so theirs is saved without a participant for a handler to add. Until then,
  # edits that aren't about the participant go through.
  def participant_link_due?
    return category_changed? if persisted?

    reported_by.nil? || event.nil? || reported_by.can_view_participants?(event)
  end

  # Only links being added: people linked earlier stay, even if they have since
  # left the event's staff.
  def linked_people_on_event
    links = association(:incident_participants).target + association(:incident_helping_staff).target
    messages = links.select(&:new_record?).reject(&:valid?).flat_map { |link| link.errors[:base] }
    if will_save_change_to_participant_event_id? && participant_event && participant_event.event_id != event_id
      messages << IncidentParticipant::NOT_ON_EVENT
    end
    messages.uniq.each { |message| errors.add(:base, message) }
  end

  def discard_medications
    self.medication_dispensed = false
    medications.each(&:mark_for_destruction)
  end
end
