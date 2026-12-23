module Admin
  class EventStaffController < BaseController
    before_action :require_event_selected
    # Anyone working the event can see who's on it and their training, and
    # add volunteers from here; changing the staff themselves is for admins.
    before_action :require_event_admin_access, except: :index
    before_action :set_event_role_assignment, only: [ :update, :destroy ]

    def index
      @event_role_assignments = current_event.event_role_assignments
        .includes(user: :staff_profile)
        .order("users.email")
      @volunteers = current_event.event_volunteers.includes(user: :staff_profile).order("users.email")
      # Who's ineligible stays with the people who manage staff.
      @training_status = TrainingStatus.for_event(current_event, include_ineligible: can_manage_staff?,
        include_unconfirmed: current_user.global_admin?)
      # Series owners and organizers work every event in the series without a
      # role on each, so they're listed separately for their training.
      @series_team = User.includes(:staff_profile).where(id: TrainingStatus.series_member_ids(current_event))
        .where.not(id: @event_role_assignments.map(&:user_id)).order(:email)
      # Background checks are for global admins alone.
      if current_user.global_admin?
        @background_checks = BackgroundCheck.latest_for(@event_role_assignments.map(&:user_id) + @volunteers.map(&:user_id) + @series_team.map(&:id))
      end
    end

    def new
      @event_role_assignment = current_event.event_role_assignments.build
    end

    def create
      email = params[:email]&.strip&.downcase

      unless email.present? && email.match?(URI::MailTo::EMAIL_REGEXP)
        redirect_to admin_event_staff_index_path(current_event), alert: "Please enter a valid email address."
        return
      end

      user = User.find_by(email: email) || User.create!(email: email, name: email.split("@").first.titleize)

      @event_role_assignment = current_event.event_role_assignments.build(
        user: user,
        role: event_role_assignment_params[:role],
        pending_acceptance: user != current_user
      )

      if @event_role_assignment.save
        notify_new_staff_member(@event_role_assignment)
        redirect_to admin_event_staff_index_path(current_event), notice: "Staff member added."
      else
        render :new, status: :unprocessable_entity
      end
    end

    # Inline edit on the staff table: the console's role cell submits here and
    # gets the cell back, in read mode on success or still editing with the
    # error underneath on failure. Without Turbo it falls back to a redirect.
    def update
      role = event_role_assignment_params[:role].to_s
      error = role_change_refusal(@event_role_assignment)
      error ||= "Choose one of the listed roles." unless EventRoleAssignment.roles.key?(role)

      if error.nil? && (revoked = @event_role_assignment.change_role(role))
        audit_removed_access(api_tokens: revoked)
        keys_notice = revoked_api_tokens_notice(revoked)
        respond_to do |format|
          format.turbo_stream { render_role_cell(saved: true, keys_notice: keys_notice) }
          format.html do
            redirect_to admin_event_staff_index_path(current_event),
              notice: [ "#{@event_role_assignment.user.email} is now #{role_label(role)}.", keys_notice ].compact.join(" ")
          end
        end
      else
        error ||= role_change_error_message(@event_role_assignment, role)
        @event_role_assignment.restore_attributes
        respond_to do |format|
          format.turbo_stream { render_role_cell(error: error, attempted_role: role, status: :unprocessable_entity) }
          format.html { redirect_to admin_event_staff_index_path(current_event), alert: error }
        end
      end
    end

    def destroy
      if @event_role_assignment.inherited_from_series?
        redirect_to admin_event_staff_index_path(current_event),
          alert: "#{@event_role_assignment.user.email} is a series #{@event_role_assignment.series_role} — their access is inherited from the series, so they can't be removed here. Manage them from the series members page."
        return
      end

      revoked = @event_role_assignment.remove!
      audit_removed_access(api_tokens: revoked)
      redirect_to admin_event_staff_index_path(current_event),
        notice: [ "Staff member removed.", revoked_api_tokens_notice(revoked) ].compact.join(" ")
    end

    private

    def set_event_role_assignment
      @event_role_assignment = current_event.event_role_assignments.find(params[:id])
    end

    def event_role_assignment_params
      params.require(:event_role_assignment).permit(:role)
    end

    # Why this row's role can't be changed here, or nil when it can. The index
    # uses the same check to lock the cell, so the two can't disagree.
    def role_change_refusal(assignment)
      if !can_manage_staff?
        "Only event admins can change roles."
      elsif assignment.inherited_from_series?
        "Series #{assignment.series_role}s are event admins on every event in the series. Change their role from the series members page."
      elsif assignment.user_id == current_user.id && !current_user.global_admin?
        "You can't change your own role. Ask another event admin."
      end
    end
    helper_method :role_change_refusal

    def role_change_error_message(assignment, role)
      if assignment.errors.of_kind?(:role, :taken)
        "#{assignment.user.email} already has the #{role_label(role)} role on this event."
      else
        assignment.errors.full_messages.to_sentence.presence || "The role couldn't be changed."
      end
    end

    def role_label(role)
      EventRoleAssignment::ROLE_DETAILS.dig(role.to_s, :label) || role.to_s.titleize
    end

    def render_role_cell(saved: false, keys_notice: nil, error: nil, attempted_role: nil, status: :ok)
      render turbo_stream: turbo_stream.replace(
        helpers.dom_id(@event_role_assignment, :role_cell),
        partial: "admin/event_staff/role_cell",
        locals: { assignment: @event_role_assignment, saved: saved, keys_notice: keys_notice, error: error, attempted_role: attempted_role }
      ), status: status
    end

    def can_manage_staff?
      current_user.event_admin_for?(current_event)
    end
    helper_method :can_manage_staff?

    def require_event_admin_access
      return if can_manage_staff?

      redirect_to admin_root_path, alert: "Only event admins can manage staff."
    end
  end
end
