# Where everyone who works an event fills in and keeps up their staff profile
# (StaffProfile): asked for on the way into /training, and editable any time.
# Reachable from a session started with an emailed training code too.
class StaffProfilesController < ApplicationController
  include RestrictsBannedUsers

  RETURN_TO_KEY = :staff_profile_return_to
  # The only places that send people here to fill it in.
  RETURN_PREFIXES = %w[/training /admin].freeze

  before_action :require_sign_in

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

  private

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
