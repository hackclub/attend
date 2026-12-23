class ApplicationController < ActionController::Base
  include Pundit::Authorization
  include ReplicaReadRouting

  IMPERSONATION_TIMEOUT = 1.hour

  # Only allow modern browsers supporting webp images, web push, badges, import maps, CSS nesting, and CSS :has.
  allow_browser versions: :modern

  # Changes to the importmap will invalidate the etag for HTML responses
  stale_when_importmap_changes

  before_action :reset_query_counter
  before_action :keep_credential_out_of_referrer
  before_action :check_maintenance_mode
  before_action :check_impersonation_timeout
  before_action :preserve_invitation_token_for_sign_out
  before_action :set_current_attributes
  before_action :set_paper_trail_whodunnit
  before_action :confine_training_only_session

  rescue_from Pundit::NotAuthorizedError, with: :user_not_authorized
  rescue_from ActionController::InvalidAuthenticityToken, with: :handle_invalid_authenticity_token
  rescue_from ActiveRecord::RecordNotFound, with: :handle_record_not_found
  rescue_from ActionController::UnknownFormat, with: :handle_unknown_format

  helper_method :current_event, :impersonating?, :impersonator, :page_brand

  def current_event
    return @current_event if defined?(@current_event)

    @current_event = Event.find_by(id: session[:current_event_id])
  end

  # Onboarding pages for an event with branding set @page_brand to its
  # BrandTheme; the layout then adds the brand's tokens, fonts and artwork
  # (see app/assets/tailwind/brand.css).
  def page_brand
    @page_brand
  end

  def set_current_event(event)
    session[:current_event_id] = event&.id
    Current.event = event
    @current_event = event
  end

  def after_sign_out_path_for(resource_or_scope)
    token = params[:invite].presence || request.env["attend.invitation_token"] || session[:invitation_token]
    if token.present?
      session[:invitation_token] = token
      return onboarding_path(invite: token)
    end

    super
  end

  private

  # The next page gets our origin but not this address when the address is a
  # way in: analytics there would record it as the referrer.
  def keep_credential_out_of_referrer
    response.headers["Referrer-Policy"] = "strict-origin" if CredentialPaths.private_page?(request)
  end

  # Where a signed-in person starts out: the admin for anyone who can use it
  # (User#admin? — global admins, event staff, series owners and organizers),
  # unless they're also a participant and every event they staff has ended;
  # their dashboard if they're a participant, and the training page for
  # people working events who can't use the admin (read-only staff,
  # volunteers) or who've been invited to a course. nil means the home page.
  # Shared by the home page and the sign-in callback so they can't disagree.
  def landing_path_for(user)
    if user.admin? && (user.participant.blank? || user.admin_for_current_events?)
      admin_root_path
    elsif user.participant.present?
      dashboard_path
    elsif user.event_role_assignments.exists? || user.event_volunteers.exists? || user.training_course_invitations.exists?
      training_path
    elsif (invite = EventCreationInvite.usable_by(user).first)
      # Accepted an invite to create an event and hasn't yet: back to the form.
      admin_new_event_path(invite: invite.id)
    end
  end

  # A session started from an emailed training code (see TrainingSignIn)
  # reaches /training and signing out, nothing else. If the person has since
  # become someone a code can't sign in, such as by getting a role on an
  # event, the session ends and they sign in again with Hack Club Auth.
  def confine_training_only_session
    return unless session[TrainingSignIn::SESSION_KEY]

    unless user_signed_in?
      session.delete(TrainingSignIn::SESSION_KEY)
      return
    end

    unless TrainingSignIn.eligible?(current_user)
      sign_out(current_user)
      session.delete(TrainingSignIn::SESSION_KEY)
      redirect_to training_sign_in_path, alert: "Please sign in with your Hack Club account."
      return
    end

    # The staff profile is asked for on the way into training.
    return if self.class.module_parent == Training || devise_controller? ||
      is_a?(BadgeVerificationsController) || is_a?(StaffProfilesController)

    redirect_to training_path
  end

  def preserve_invitation_token_for_sign_out
    return unless signing_out?

    request.env["attend.invitation_token"] = session[:invitation_token]
  end

  def signing_out?
    devise_controller? && action_name == "destroy"
  end

  def set_current_attributes
    Current.user = current_user if respond_to?(:current_user, true)
    Current.event = current_event
    Current.request_id = request.request_id
    Current.ip_address = request.remote_ip
  end

  def user_for_paper_trail
    Current.user&.id
  end

  def require_event_selected
    unless current_event
      redirect_to root_path, alert: "Please select an event first."
    end
  end

  def user_not_authorized
    flash[:alert] = "You are not authorized to perform this action."
    redirect_back(fallback_location: root_path)
  end

  def handle_invalid_authenticity_token
    flash[:alert] = "Your session has expired. Please try again."
    redirect_back(fallback_location: root_path)
  end

  def handle_record_not_found
    flash[:alert] = "The record you were looking for could not be found. It may have been removed."
    redirect_back(fallback_location: root_path)
  end

  # A request for a format the action doesn't render (crawlers asking for
  # /dashboard.json, an Accept header of application/xml, and so on). Rails
  # would answer 406 anyway, but by raising, so every probe landed in error
  # tracking. MissingExactTemplate is the one subclass that means *we* are
  # missing an HTML template, which is a real bug, so that one still raises.
  def handle_unknown_format(exception)
    raise exception if exception.is_a?(ActionController::MissingExactTemplate)

    head :not_acceptable
  end

  def find_current_auditor
    current_user if current_user&.global_admin?
  end

  def impersonating?
    session[:impersonator_user_id].present?
  end

  # nil once the admin has been signed out everywhere: the way back to their
  # account is a session of theirs like any other.
  def impersonator
    @impersonator ||= User.find_by(id: session[:impersonator_user_id])
      &.then { |user| user if user.session_version == session[:impersonator_session_version] }
  end

  # Hands the browser back to the admin. Their session is as old as it was
  # before the impersonation; this isn't a new sign-in.
  def return_to_impersonator
    admin = impersonator
    signed_in_at = session[:impersonator_signed_in_at]
    clear_impersonation
    sign_in(:user, admin)
    SessionLifetime.stamp(request.env["warden"], signed_in_at) if signed_in_at
  end

  def clear_impersonation
    session.delete(:impersonator_user_id)
    session.delete(:impersonator_signed_in_at)
    session.delete(:impersonator_session_version)
    session.delete(:impersonation_started_at)
  end

  def check_impersonation_timeout
    return unless impersonating?
    # Skip during impersonation management actions
    return if self.class.name.include?("ImpersonationsController")
    # Someone pressing Sign out gets signed out, not handed back the admin
    # account: Devise clears the whole session, impersonation included.
    return if signing_out?

    # The impersonated session has already ended (their account is gone, or it
    # was signed out everywhere), so there is nothing left to come back from.
    if current_user.nil?
      clear_impersonation
      return
    end

    started_at = session[:impersonation_started_at]
    timeout = IMPERSONATION_TIMEOUT

    if started_at.blank? || Time.at(started_at) < timeout.ago || impersonator.nil?
      impersonator_user = impersonator
      impersonated_user_id = current_user&.id

      Rails.logger.warn("[Security] Impersonation expired: admin=#{impersonator_user&.id} target=#{impersonated_user_id} ip=#{request.remote_ip}")

      if impersonator_user&.global_admin?
        return_to_impersonator
        flash[:alert] = "Your impersonation session has expired."
      else
        clear_impersonation
        sign_out(:user)
        flash[:alert] = "Your session has expired. Please sign in again."
      end

      redirect_to root_path and return
    end
  end

  def check_maintenance_mode
    return unless Setting.maintenance_mode?
    return if admin_controller?
    return if current_user&.admin?

    render "home/maintenance", layout: "application", status: :service_unavailable
  end

  def admin_controller?
    self.class.module_parent == Admin || is_a?(Admin::BaseController)
  end

  def reset_query_counter
    QueryCounter.reset!
  end
end
