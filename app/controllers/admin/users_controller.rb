module Admin
  class UsersController < BaseController
    global_page
    before_action :require_global_admin
    before_action :set_user, only: [ :show, :edit, :update, :sign_out_everywhere ]

    def index
      scope = User.all

      if params[:search].present?
        scope = scope.where("email ILIKE :term OR name ILIKE :term", term: search_like(params[:search]))
      end

      if params[:role].present?
        scope = scope.where(global_role: params[:role])
      end

      @per_page = 50
      @total_count = scope.count
      @total_pages = [ (@total_count.to_f / @per_page).ceil, 1 ].max
      @page = (params[:page] || 1).to_i.clamp(1, @total_pages)

      @users = scope.includes(:event_role_assignments)
        .with_attached_avatar
        .order(:email)
        .offset((@page - 1) * @per_page)
        .limit(@per_page)

      @participant_records_by_user = participant_records_by_user(@users)

      # Someone who has never signed in has no User row at all, so a search by
      # their address comes back empty even though Attend knows exactly who
      # they are — imported participants complete a whole registration via the
      # guardian portal without ever holding an account. Surface those matches
      # so the lookup doesn't dead-end. Skipped when filtering by role, which
      # only exists on User.
      @unlinked_participants =
        if params[:search].present? && params[:role].blank?
          unlinked_participants_matching(search_like(params[:search]))
        else
          []
        end
    end

    def show
      @active_bans = Ban.active_for_user(@user).load
      @event_role_assignments = @user.event_role_assignments.includes(:event).order("events.starts_at DESC")
      load_participant_events
      @passports = @user.passports.includes(:paired_by, :revoked_by).order(created_at: :desc)
      @training_awards = @user.training_badge_awards.includes(:badge, :course, :awarded_by).newest_first
      @training_enrollments = @user.training_enrollments.includes(course: :lessons).where(completed_at: nil)
      @training_disclosure = @user.training_disclosures.where.not(review_status: "not_required").newest_first.first
    end

    def new
      @user = User.new
    end

    def create
      @user = User.new(user_create_params)

      if @user.save
        redirect_to admin_user_path(@user), notice: "User created successfully."
      else
        render :new, status: :unprocessable_entity
      end
    end

    def edit
      @event_role_assignments = @user.event_role_assignments.includes(:event).order("events.starts_at DESC")
      load_participant_events
    end

    def update
      attrs = user_params
      remove_avatar = attrs.delete(:remove_avatar) == "1"
      attrs.delete(:avatar) if remove_avatar

      @user.avatar.purge if remove_avatar

      if @user.update(attrs)
        redirect_to admin_user_path(@user), notice: "User updated successfully."
      else
        flash.now[:alert] = @user.errors.full_messages.to_sentence
        render :edit, status: :unprocessable_entity
      end
    end

    def sign_out_everywhere
      @user.end_all_sessions!
      AuditLog.log!(action: "sign_out_everywhere", record: @user, actor: current_user, metadata: admin_audit_metadata)
      redirect_to admin_user_path(@user), notice: "#{@user.display_name_or_fallback} is signed out everywhere."
    end

    private

    def search_like(term)
      "%#{ActiveRecord::Base.sanitize_sql_like(term)}%"
    end

    def load_participant_events
      @participant_records = @user.participant_records.includes(participant_events: :event).to_a
      @participant_events = @participant_records
        .flat_map(&:participant_events)
        .select(&:event)
        .sort_by { |pe| pe.event.starts_at || Time.at(0) }
        .reverse
    end

    # One query for the whole page rather than one per row. Registrations are
    # matched by email as well as by the account link (see
    # User#participant_records), which no association can eager-load.
    def participant_records_by_user(users)
      users = users.to_a
      return {} if users.empty?

      emails = users.filter_map { |user| user.email&.downcase }.uniq
      records = Participant
        .where(user_id: users.map(&:id))
        .or(Participant.where("LOWER(participants.email) IN (?)", emails))
        .includes(participant_events: :event)
        .to_a

      users.to_h do |user|
        email = user.email&.downcase
        [ user.id, records.select { |p| p.user_id == user.id || (email.present? && p.email&.downcase == email) } ]
      end
    end

    UNLINKED_PARTICIPANT_LIMIT = 25

    def unlinked_participants_matching(term)
      # `user_id` only gets filled in when someone runs through onboarding, so a
      # null there doesn't mean "no account" — the person may well have signed
      # in and be listed in the table above. Match on the email instead, or the
      # panel ends up telling admins nobody signed in right below the account
      # that did.
      Participant.where(user_id: nil)
        .where.not(
          "EXISTS (SELECT 1 FROM users WHERE LOWER(users.email) = LOWER(participants.email))"
        )
        .where(
          "email ILIKE :term OR preferred_name ILIKE :term " \
          "OR CONCAT(legal_first_name, ' ', legal_last_name) ILIKE :term",
          term: term
        )
        .includes(participant_events: :event)
        .order(:email)
        .limit(UNLINKED_PARTICIPANT_LIMIT)
        .to_a
    end

    def set_user
      @user = User.find(params[:id])
    end

    def user_params
      permitted = [ :global_role, :display_name, :avatar, :remove_avatar ]
      permitted << :incident_reports_access if can_grant_incident_reports_access?(@user)
      params.require(:user).permit(*permitted)
    end

    def user_create_params
      permitted = [ :email, :name, :global_role ]
      permitted << :incident_reports_access if can_grant_incident_reports_access?(nil)
      params.require(:user).permit(*permitted)
    end

    # Only someone who can already open reports to HQ hands that access out,
    # or any global admin could switch it on for themselves. Nobody changes
    # their own, so the last person with access can't lock everyone out by
    # accident.
    def can_grant_incident_reports_access?(user)
      current_user.incident_reports_access? && (user.nil? || user.new_record? || user != current_user)
    end
    helper_method :can_grant_incident_reports_access?

    def require_global_admin
      unless current_user.global_admin?
        redirect_to admin_root_path, alert: "Only global admins can access user management."
      end
    end
  end
end
