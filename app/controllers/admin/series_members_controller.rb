module Admin
  class SeriesMembersController < BaseController
    global_page
    before_action :set_series
    before_action :require_series_owner_access

    def index
      @series_role_assignments = @series.series_role_assignments
        .includes(:user)
        .order("users.email")
    end

    def new
      @series_role_assignment = @series.series_role_assignments.build
    end

    def create
      email = params[:email]&.strip&.downcase

      unless email.present? && email.match?(URI::MailTo::EMAIL_REGEXP)
        redirect_to admin_series_members_path(@series), alert: "Please enter a valid email address."
        return
      end

      user = User.find_by(email: email) || User.create!(email: email, name: email.split("@").first.titleize)

      @series_role_assignment = @series.series_role_assignments.build(
        user: user,
        role: series_role_assignment_params[:role],
        pending_acceptance: user != current_user
      )

      if @series_role_assignment.save
        redirect_to admin_series_members_path(@series), notice: "Member added. They'll be asked to confirm in Attend."
      else
        render :new, status: :unprocessable_entity
      end
    end

    def destroy
      @series_role_assignment = @series.series_role_assignments.find(params[:id])
      removal = @series_role_assignment.remove!
      audit_removed_access(api_tokens: removal.api_tokens, event_roles: removal.event_roles)
      redirect_to admin_series_members_path(@series), notice: removal_notice(@series_role_assignment.user, removal)
    end

    private

    def removal_notice(user, removal)
      parts = [ "Member removed." ]
      if removal.event_roles.any?
        parts << "They are no longer an event admin on #{removal.event_roles.map { |role| role.event.name }.to_sentence}."
      end
      parts << revoked_api_tokens_notice(removal.api_tokens)

      kept = user.event_role_assignments.where(event: @series.events).includes(:event).map { |role| role.event.name }.uniq
      parts << "They still have another staff role on #{kept.to_sentence}." if kept.any?
      parts.compact.join(" ")
    end

    def set_series
      @series = EventSeries.find_by!(slug: params[:series_slug])
    end

    def series_role_assignment_params
      params.require(:series_role_assignment).permit(:role)
    end

    def require_series_owner_access
      return if policy(@series).manage_members?

      redirect_to admin_series_path(@series), alert: "Only series owners can manage members."
    end
  end
end
