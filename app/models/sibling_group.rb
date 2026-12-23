class SiblingGroup < ApplicationRecord
  self.implicit_order_column = "created_at"

  has_paper_trail

  has_many :sibling_memberships, dependent: :destroy
  has_many :participants, through: :sibling_memberships

  validates :participants, length: { minimum: 2 }, on: :update

  # Groups with at least two members registered for the event. Groups belong to
  # participants rather than events, so one can also hold someone who isn't.
  def self.for_event(event)
    where(
      id: SiblingMembership
        .where(participant_id: event.participant_events.select(:participant_id))
        .group(:sibling_group_id)
        .having("COUNT(DISTINCT sibling_memberships.participant_id) > 1")
        .select(:sibling_group_id)
    )
  end

  def participants_at(event)
    participants.select { |participant| participant.participant_events.any? { |pe| pe.event_id == event.id } }
  end

  def reaches_beyond?(event)
    participants_at(event).size < participants.size
  end

  def participant_names
    participants.map(&:display_name).join(", ")
  end
end
