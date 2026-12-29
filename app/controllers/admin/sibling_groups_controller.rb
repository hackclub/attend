module Admin
  class SiblingGroupsController < BaseController
    skip_after_action :log_admin_action

    before_action :set_event
    before_action :require_event_selected
    before_action :authorize_rooming!

    def index
      @sibling_groups = event_sibling_groups.preload(participants: :participant_events)

      @event_participants = @event.participants.includes(:sibling_groups).order(:legal_last_name, :legal_first_name)
    end

    def create
      requested_ids = Array(params[:participant_ids]).compact_blank.map(&:to_s).uniq

      if requested_ids.size < 2
        render json: { error: "At least 2 participants required" }, status: :unprocessable_entity
        return
      end

      # Only participants registered for the event in the URL. Anything else
      # (another event's participants, unknown ids) rejects the whole request
      # rather than quietly building a smaller group.
      participants = @event.participants.where(id: requested_ids).distinct.to_a

      if participants.size != requested_ids.size
        render json: { error: "Participants must belong to this event" }, status: :unprocessable_entity
        return
      end

      sibling_group = SiblingGroup.create!(label: params[:label])
      participants.each do |p|
        sibling_group.sibling_memberships.create!(participant: p)
      end

      respond_to do |format|
        format.turbo_stream do
          render turbo_stream: turbo_stream.append("sibling_groups_list",
            partial: "admin/sibling_groups/sibling_group",
            locals: { sibling_group: sibling_group })
        end
        format.json { render json: sibling_group }
      end
    end

    def update
      sibling_group = event_sibling_groups.find(params[:id])
      return refuse_shared_group unless may_change?(sibling_group)

      sibling_group.update!(label: params[:label])

      head :ok
    end

    def destroy
      sibling_group = event_sibling_groups.find(params[:id])
      return refuse_shared_group unless may_change?(sibling_group)

      sibling_group.destroy

      respond_to do |format|
        format.turbo_stream { render turbo_stream: turbo_stream.remove("sibling_group_#{sibling_group.id}") }
        format.json { head :ok }
      end
    end

    private

    # Sibling groups aren't owned by an event; a group is in scope when at
    # least two of its members are registered for the event in the URL. Every
    # action looks groups up through this so one event's rooming staff can't
    # reach another event's groups by id.
    def event_sibling_groups
      SiblingGroup.for_event(@event)
    end

    # Renaming or removing a group changes it for everyone in it, so one that
    # also holds someone from outside this event isn't this event's to change.
    def may_change?(sibling_group)
      current_user.global_admin? || !sibling_group.reaches_beyond?(@event)
    end

    def refuse_shared_group
      message = "This group includes someone who isn't at this event, so it can't be changed here."

      respond_to do |format|
        format.json { render json: { error: message }, status: :forbidden }
        format.any { redirect_to setup_admin_event_rooming_wizard_path(@event.slug), alert: message, status: :see_other }
      end
    end

    def set_event
      @event = Event.find_by!(slug: params[:event_slug])
    end

    def authorize_rooming!
      authorize @event, :manage_rooming?
    end
  end
end
