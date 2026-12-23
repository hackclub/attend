# A ticket linked to an event belongs to that event's staff. Before it is
# linked, it belongs to staff of the events its sender is known from (see
# Ticket.sender_event_ids_for), and only a ticket from someone we can't place
# goes to the shared queue that staff of every current event work.
class TicketPolicy < ApplicationPolicy
  def index?
    user.global_admin? || user.support_staff_event_ids.any?
  end

  def show?
    return true if user.global_admin?

    if record.event_id.present?
      record.event_id.in?(user.support_staff_event_ids)
    elsif record.sender_event_ids.any?
      record.sender_event_ids.intersect?(user.support_staff_event_ids)
    else
      user.support_inbox_triage_access?
    end
  end

  def update?
    show?
  end

  def close?
    update?
  end

  def reopen?
    update?
  end

  def assign?
    update?
  end

  def set_event?
    update?
  end

  def set_subject?
    update?
  end

  def merge?
    update?
  end

  # The collection action itself only needs inbox access; each ticket in the
  # batch is still checked against #update? before it is closed.
  def bulk_close?
    index?
  end

  class Scope < ApplicationPolicy::Scope
    def resolve
      return scope.all if user.global_admin?

      unlinked = scope.where(event_id: nil)
      staffed = scope.where(event_id: user.support_staff_event_ids)
                     .or(unlinked.where("tickets.sender_event_ids && ARRAY[?]::uuid[]", user.support_staff_event_ids))
      if user.support_inbox_triage_access?
        staffed.or(unlinked.where(sender_event_ids: []))
      else
        staffed
      end
    end
  end
end
