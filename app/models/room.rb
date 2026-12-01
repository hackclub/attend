class Room < ApplicationRecord
  self.implicit_order_column = "created_at"

  scope :ordered, -> { order(Arel.sql("position IS NULL, position ASC, created_at ASC")) }

  has_paper_trail

  belongs_to :event
  belongs_to :rooming_context
  has_many :room_assignments, dependent: :destroy
  has_many :participant_events, through: :room_assignments

  validates :capacity, presence: true, numericality: { greater_than: 0 }
  validates :name, uniqueness: { scope: :rooming_context_id, allow_nil: true }
  validate :rooming_context_matches_event
  validate :fits_its_occupants, on: :update

  before_validation { self.event ||= rooming_context&.event }

  scope :with_availability, -> { includes(:room_assignments).where("(SELECT COUNT(*) FROM room_assignments WHERE room_assignments.room_id = rooms.id) < rooms.capacity") }
  scope :staff_rooms, -> { where(staff_only: true) }
  scope :participant_rooms, -> { where(staff_only: false) }

  def full?
    remaining_capacity <= 0
  end

  def occupants
    participant_events.includes(:participant)
  end

  def display_name
    name.presence || "Room #{id.first(8)}"
  end

  def gender_summary
    genders = room_assignments.filter_map do |ra|
      ra.participant_event&.accommodation&.gender_identity
    end
    genders.uniq.join(", ")
  end

  def age_range
    ages = occupant_ages
    return nil if ages.empty?

    min_age, max_age = ages.minmax
    min_age == max_age ? "#{min_age}" : "#{min_age}-#{max_age}"
  end

  def age_gap
    ages = occupant_ages
    return 0 if ages.size < 2

    ages.max - ages.min
  end

  def has_trans_nb_pairing?
    return false if room_assignments.size < 2

    room_assignments.any?(&:trans_nb_flagged?)
  end

  def staff_names_list
    return [] if staff_names.blank?

    staff_names.split(/[,;]/).map(&:strip).reject(&:blank?)
  end

  def staff_count
    staff_names_list.size
  end

  def has_staff?
    staff_names.present?
  end

  def has_participants?
    room_assignments.any?
  end

  def total_occupancy
    room_assignments.size + staff_count
  end

  def remaining_capacity
    capacity - total_occupancy
  end

  def can_add_staff?
    !has_participants? && remaining_capacity > 0
  end

  def can_add_participants?
    !staff_only? && !has_staff? && remaining_capacity > 0
  end

  # Re-derives the safeguarding flags on everyone in the room from who's in
  # it now, so a move in or out never leaves a stale age-gap or a missing
  # trans/nb pairing behind. Other flags (the auto-assigner's sibling note)
  # are kept.
  def refresh_flags!
    assignments = room_assignments.includes(participant_event: [ :accommodation, :participant ]).to_a
    event_date = event.local_start_date || Date.current
    ages = assignments.filter_map { |ra| ra.participant_event.participant.age_on(event_date) }
    gap = ages.size >= 2 ? ages.max - ages.min : 0
    trans_nb = assignments.any? { |ra| ra.participant_event.accommodation&.trans_or_nb? }

    assignments.each do |assignment|
      flags = assignment.flags.except("age_gap", "trans_nb_pairing")
      flags["age_gap"] = gap if gap > 2
      flags["trans_nb_pairing"] = true if trans_nb
      assignment.update!(flags: flags) if flags != assignment.flags
    end
  end

  private

  def rooming_context_matches_event
    return unless rooming_context && event_id

    errors.add(:rooming_context, "belongs to a different event") if rooming_context.event_id != event_id
  end

  # Counted in SQL: a room's loaded assignments can be stale by the time an
  # edit is saved. Staff and participants don't share a room, and nobody is
  # assigned to a staff-only one.
  def fits_its_occupants
    assigned = room_assignments.count
    occupancy = assigned + staff_count

    errors.add(:capacity, "can't be less than the #{occupancy} already in the room") if capacity && capacity < occupancy
    errors.add(:staff_names, "can't be added to a room with participants in it") if assigned.positive? && staff_names.present?
    errors.add(:staff_only, "can't be set on a room with participants in it") if assigned.positive? && staff_only?
  end

  def occupant_ages
    event_date = event.local_start_date || Date.current
    room_assignments.filter_map { |ra| ra.participant_event&.participant&.age_on(event_date) }
  end
end
