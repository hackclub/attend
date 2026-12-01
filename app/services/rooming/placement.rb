module Rooming
  # Puts one person in a room in a stay, or takes them out of the one they
  # have. Shared by the wizard's drag and drop and the MCP toolbox so both
  # follow the same rules:
  #
  # - The target is checked before anything changes, so a refused move leaves
  #   the person in the room they had.
  # - The stay is row-locked for the change, so two moves into the last bed
  #   can't both land.
  # - In a stay that's only for people on its list, someone given a room joins
  #   the list, or taking them off the list later wouldn't free the room.
  # - Both rooms' safeguarding flags are re-derived from who's in them after.
  class Placement
    Result = Data.define(:ok, :error, :assignment) do
      def ok? = ok
    end

    def initialize(stay, added_by: nil)
      @stay = stay
      @added_by = added_by
    end

    def place(participant_event, room)
      return refuse("#{room.display_name} isn't in #{@stay.name}.") unless room.rooming_context_id == @stay.id
      return refuse("They aren't registered for this event.") unless participant_event.event_id == @stay.event_id
      if participant_event.status.in?(%w[withdrawn rejected])
        return refuse("They're #{participant_event.status}, so they don't need a room.")
      end

      @stay.transaction do
        @stay.lock!
        room.reload
        current = assignment_for(participant_event)
        next Result.new(ok: true, error: nil, assignment: current) if current&.room_id == room.id

        error = refusal_for(room)
        next refuse(error) if error

        Rooming::Roster.new(@stay, added_by: @added_by).add(participant_event, source: :manual) if @stay.eligible_only?

        previous_room = current&.room
        current&.destroy!
        assignment = RoomAssignment.create!(room: room, participant_event: participant_event)
        previous_room&.refresh_flags!
        room.refresh_flags!
        Result.new(ok: true, error: nil, assignment: assignment.reload)
      end
    end

    def remove(participant_event)
      @stay.transaction do
        @stay.lock!
        assignment = assignment_for(participant_event)
        next Result.new(ok: true, error: nil, assignment: nil) unless assignment

        room = assignment.room
        assignment.destroy!
        room.refresh_flags!
        Result.new(ok: true, error: nil, assignment: nil)
      end
    end

    private

    def assignment_for(participant_event)
      RoomAssignment.find_by(rooming_context_id: @stay.id, participant_event_id: participant_event.id)
    end

    def refusal_for(room)
      if room.staff_only?
        "#{room.display_name} is a staff room."
      elsif room.has_staff?
        "#{room.display_name} has staff in it."
      elsif room.remaining_capacity <= 0
        "#{room.display_name} is full."
      end
    end

    def refuse(error)
      Result.new(ok: false, error: error, assignment: nil)
    end
  end
end
