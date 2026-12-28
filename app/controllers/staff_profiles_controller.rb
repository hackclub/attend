# Where everyone who works an event fills in and keeps up their staff profile
# (StaffProfile): asked for on the way into /training, and editable any time.
# Reachable from a session started with an emailed training code too.
class StaffProfilesController < ApplicationController
  include RestrictsBannedUsers

  RETURN_TO_KEY = :staff_profile_return_to
  # The only places that send people here to fill it in.
  RETURN_PREFIXES = %w[/training /admin].freeze

  before_action :require_sign_in
  before_action :load_places_to_confirm, only: [ :edit, :update ]

  def edit
    @profile = current_user.staff_profile || current_user.build_staff_profile(StaffProfile.prefill_for(current_user))
    @prefilled_from_hack_club = @profile.new_record? && current_user.hack_club_account_id.present?
  end

  def update
    @profile = current_user.staff_profile || current_user.build_staff_profile
    # Finishing a profile carried over from the old training details counts
    # as a first time too: they were sent here from somewhere.
    first_time = !@profile.complete?
    @profile.assign_attributes(profile_params)

    if @profile.save
      destination = first_time ? (safe_return_path(session.delete(RETURN_TO_KEY)) || default_destination) : edit_staff_profile_path
      redirect_to destination, notice: first_time ? "Thanks — your details are saved." : "Your details are updated."
    else
      render :edit, status: :unprocessable_entity
    end
  rescue ActiveRecord::RecordNotUnique
    # A second tab saved first; update that one instead.
    current_user.reload
    retry
  end

  # They're working the event or series somebody added them to, so its
  # organizers may see them (see AwaitsAcceptance).
  def confirm_place
    return redirect_to edit_staff_profile_path, alert: "Only they can confirm this." if impersonating?

    place = place_to_confirm
    place.update!(pending_acceptance: false)
    redirect_to edit_staff_profile_path, notice: "Thanks — you're confirmed for #{place_name(place)}."
  end

  # They're not: it goes, along with any access it gave and the API keys they
  # issued through it, as when an organizer removes them. Event admin roles
  # they had confirmed before a series added them stay.
  def decline_place
    return redirect_to edit_staff_profile_path, alert: "Only they can decline this." if impersonating?

    place = place_to_confirm
    event_roles = api_tokens = []
    case place
    when EventRoleAssignment
      api_tokens = place.remove!
    when SeriesRoleAssignment
      removal = place.remove!(keep_earlier_roles: true)
      event_roles, api_tokens = removal.event_roles, removal.api_tokens
    else
      place.destroy!
    end
    audit_removed_access(api_tokens: api_tokens, event_roles: event_roles)
    redirect_to edit_staff_profile_path, notice: decline_notice(place, event_roles, api_tokens)
  end

  private

  PLACES = {
    "staff" => :event_role_assignments, "series" => :series_role_assignments, "volunteer" => :event_volunteers
  }.freeze

  def load_places_to_confirm
    @places_to_confirm = current_user.places_to_confirm
  end

  def place_to_confirm
    current_user.public_send(PLACES.fetch(params[:kind])).unconfirmed.find(params[:id])
  end

  def place_name(place)
    place.is_a?(SeriesRoleAssignment) ? place.event_series.name : place.event.name
  end
  helper_method :place_name

  def decline_notice(place, event_roles, api_tokens)
    parts = [ "You've been removed from #{place_name(place)}." ]
    if event_roles.any?
      parts << "You're no longer an event admin on #{event_roles.map { |role| role.event.name }.to_sentence}."
    end
    parts << "API keys you issued were revoked: #{api_tokens.map(&:name).to_sentence}." if api_tokens.any?
    parts.join(" ")
  end

  # The same rows Admin::BaseController#audit_removed_access writes.
  def audit_removed_access(api_tokens:, event_roles: [])
    metadata = { ip: request.remote_ip, user_agent: request.user_agent, controller: controller_name }
    event_roles.each do |assignment|
      AuditLog.log!(action: :remove_team_member, record: assignment, actor: current_user, event: assignment.event,
        metadata: metadata.merge(role: assignment.role))
    end
    api_tokens.each do |token|
      AuditLog.log!(action: :revoke, record: token, actor: current_user, event: token.try(:event), metadata: metadata)
    end
  end

  # Volunteers often have no Hack Club account, so signed-out visitors get
  # the page offering both Hack Club Auth and an emailed code.
  def require_sign_in
    return if user_signed_in?

    session[:training_return_to] = edit_staff_profile_path
    redirect_to training_sign_in_path
  end

  def profile_params
    params.require(:staff_profile).permit(
      *StaffProfile::CONTACT_FIELDS, :health_response, *StaffProfile::HEALTH_FIELDS,
      emergency_contacts_attributes: [ :id, :priority, *StaffEmergencyContact::FIELDS ]
    )
  end

  def default_destination
    current_user.admin? && !training_only_session? ? admin_root_path : training_path
  end

  def training_only_session?
    session[TrainingSignIn::SESSION_KEY].present?
  end

  def safe_return_path(location)
    path = url_from(location.to_s)
    path if path && RETURN_PREFIXES.any? { |prefix| path == prefix || path.start_with?("#{prefix}/") }
  end
end
