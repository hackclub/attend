module Admin
  # Everyone who works Hack Club events, in one place: staff on an event,
  # series teams and volunteers, with the profile each has filled in
  # (StaffProfile), their declarations and their training. Global admins
  # only; opening someone's profile is audit-logged.
  class PeopleController < BaseController
    include AdminPeopleAccess

    PROFILE_FILTERS = {
      "complete" => "Profile complete",
      "incomplete" => "Profile incomplete",
      "none" => "No profile"
    }.freeze
    CHECK_FILTERS = {
      "none" => "No background check",
      "expiring" => "Check expiring or expired"
    }.freeze
    PER_PAGE = 50

    before_action :set_person, except: :index

    def index
      scope = people_scope
      scope = scope.where("users.email ILIKE :term OR users.name ILIKE :term", term: "%#{ActiveRecord::Base.sanitize_sql_like(params[:search])}%") if params[:search].present?
      @profile_filter = params[:profile].presence_in(PROFILE_FILTERS.keys)
      scope = filter_by_profile(scope, @profile_filter)
      @check_filter = params[:check].presence_in(CHECK_FILTERS.keys)
      scope = filter_by_check(scope, @check_filter)

      @total_count = scope.count
      @total_pages = [ (@total_count.to_f / PER_PAGE).ceil, 1 ].max
      @page = (params[:page] || 1).to_i.clamp(1, @total_pages)
      @people = scope.includes(:staff_profile).order(:email).offset((@page - 1) * PER_PAGE).limit(PER_PAGE).load

      ids = @people.map(&:id)
      @event_role_counts = EventRoleAssignment.where(user_id: ids).group(:user_id).distinct.count(:event_id)
      @series_role_counts = SeriesRoleAssignment.where(user_id: ids).group(:user_id).count
      @volunteer_counts = EventVolunteer.where(user_id: ids).group(:user_id).count
      @badge_counts = TrainingBadgeAward.where(user_id: ids).group(:user_id).distinct.count(:training_badge_id)
      @disclosures = TrainingDisclosure.where(user_id: ids).where.not(review_status: "not_required")
        .newest_first.group_by(&:user_id).transform_values(&:first)
      @background_checks = BackgroundCheck.latest_for(ids)
      @pending_declarations = TrainingDisclosure.review_pending.count
    end

    def show
      @profile = @person.staff_profile
      return unless @profile

      AuditLog.log_view_later(record: @profile, actor: current_user, metadata: { what: "staff_profile" })
    end

    def declarations
      @disclosures = @person.training_disclosures.includes(:course).newest_first
    end

    def training
      @awards = @person.training_badge_awards.includes(:badge, :course, :awarded_by).newest_first
      @enrollments = @person.training_enrollments.includes(course: :lessons).where(completed_at: nil)
    end

    def roles
      @event_role_assignments = @person.event_role_assignments.includes(:event).order("events.starts_at DESC")
      @series_role_assignments = @person.series_role_assignments.includes(:event_series)
      @volunteers = @person.event_volunteers.includes(:event).order("events.starts_at DESC")
    end

    private

    def set_person
      @person = User.find(params[:id])
    end

    # Anyone with a role on an event or a series, any volunteer, and anyone
    # who has filled in a profile on their way into training.
    def people_scope
      User.where(id: EventRoleAssignment.select(:user_id))
        .or(User.where(id: SeriesRoleAssignment.select(:user_id)))
        .or(User.where(id: EventVolunteer.select(:user_id)))
        .or(User.where(id: StaffProfile.select(:user_id)))
    end

    # "Expiring" goes by any clear check running out, which is close enough
    # for a to-do list: the person's page shows which one is latest.
    def filter_by_check(scope, filter)
      case filter
      when "none" then scope.where.not(id: BackgroundCheck.select(:user_id))
      when "expiring"
        scope.where(id: BackgroundCheck.where(status: "clear")
          .where(expires_on: ..(Date.current + BackgroundCheck::EXPIRING_WITHIN)).select(:user_id))
      else scope
      end
    end

    def filter_by_profile(scope, filter)
      complete = StaffProfile.where.not(completed_at: nil).select(:user_id)

      case filter
      when "complete" then scope.where(id: complete)
      when "incomplete" then scope.where(id: StaffProfile.where(completed_at: nil).select(:user_id))
      when "none" then scope.where.not(id: StaffProfile.select(:user_id))
      else scope
      end
    end
  end
end
