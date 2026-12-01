class RoomAssignment < ApplicationRecord
  self.implicit_order_column = "created_at"

  has_paper_trail

  belongs_to :room
  belongs_to :participant_event
  belongs_to :rooming_context

  has_one :participant, through: :participant_event
  has_one :event, through: :room
  has_one :accommodation, through: :participant_event

  validates :participant_event_id, uniqueness: { scope: :rooming_context_id, message: "is already assigned to a room for this stay" }
  validate :room_not_full, on: :create
  validate :room_takes_participants, on: :create
  validate :same_event_as_room, on: :create
  validate :on_the_stays_list, on: :create

  # Copied from the room so "one room per person per stay" can be a unique
  # index rather than a check that races.
  before_validation { self.rooming_context_id = room&.rooming_context_id }

  scope :main_stay, -> { where(rooming_context_id: RoomingContext.main.select(:id)) }
  scope :staff_overrides, -> { where(staff_override: true) }
  scope :needing_acknowledgment, -> {
    joins(:room)
      .where("flags->>'trans_nb_pairing' = 'true' AND trans_nb_acknowledged = false")
      .where("(SELECT COUNT(*) FROM room_assignments ra2 WHERE ra2.room_id = room_assignments.room_id) >= 2")
  }

  def trans_nb_flagged?
    flags["trans_nb_pairing"] == true || participant_event&.accommodation&.trans_or_nb?
  end

  def age_gap_violation?
    (flags["age_gap"] || 0) > 2
  end

  def display_flags
    result = []
    result << "Age gap: #{flags['age_gap']}y" if flags["age_gap"]&.> 2
    result << "Trans/NB pairing" if flags["trans_nb_pairing"]
    result << "18 with non-18 sibling" if flags["18_with_non18_sibling"]
    result
  end

  private

  def room_takes_participants
    return unless room

    errors.add(:room, "is for staff only") if room.staff_only?
    errors.add(:room, "has staff in it") if room.has_staff?
  end

  def same_event_as_room
    return unless room && participant_event

    errors.add(:participant_event, "isn't registered for this event") if participant_event.event_id != room.event_id
  end

  # Being on an eligible-only stay's list is what puts someone in it; a room
  # without that would outlive their removal from the list.
  def on_the_stays_list
    stay = room&.rooming_context
    return unless stay&.eligible_only? && participant_event

    unless stay.roster_entries.exists?(participant_event_id: participant_event.id)
      errors.add(:participant_event, "isn't on #{stay.name}'s list")
    end
  end

  def room_not_full
    return unless room

    # Count in SQL so a stale loaded association can't let a room overfill
    occupied = room.room_assignments.where.not(id: id).count + room.staff_count
    if occupied >= room.capacity
      errors.add(:room, "is already at capacity")
    end
  end
end
