module Admin
  # The background checks on file for one person, recorded by hand by global
  # admins. Looking at them is audit-logged, like the rest of the profile.
  class BackgroundChecksController < BaseController
    include AdminPeopleAccess

    before_action :set_person
    before_action :set_check, only: [ :edit, :update ]

    def index
      @checks = @person.background_checks.includes(:recorded_by).newest_first
      AuditLog.log_view_later(record: @person, actor: current_user, metadata: { what: "background_checks" })
    end

    def new
      @check = @person.background_checks.build(status: "in_progress")
    end

    def create
      @check = @person.background_checks.build(check_params.merge(recorded_by: current_user))

      if @check.save
        @record = @check
        redirect_to admin_person_background_checks_path(@person), notice: "Background check recorded."
      else
        render :new, status: :unprocessable_entity
      end
    end

    def edit
    end

    def update
      if @check.update(check_params)
        @record = @check
        redirect_to admin_person_background_checks_path(@person), notice: "Background check updated."
      else
        render :edit, status: :unprocessable_entity
      end
    end

    private

    def set_person
      @person = User.find(params[:person_id])
    end

    def set_check
      @check = @person.background_checks.find(params[:id])
    end

    def check_params
      params.require(:background_check).permit(:provider, :package, :status, :completed_on, :expires_on, :external_reference, :note)
    end
  end
end
