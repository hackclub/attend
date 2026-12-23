class OnboardingController < ApplicationController
  include RestrictsBannedUsers
  include TravelLegDateMerging
  include PhysicalDocumentUploads
  include OptionalDocumentEnrolment
  include OnboardingAccountsStep
  include DocusealStatusPolling
  include DirectUploadedBlobs

  before_action :force_html_format, except: [ :documents_status ]
  before_action :store_invitation_token
  before_action :prepare_invitation_entry
  before_action :authenticate_user!
  before_action :process_invitation
  before_action :load_participant_event
  before_action :apply_event_brand
  before_action :redirect_if_withdrawn
  before_action :redirect_if_locked, except: [ :index, :waiver, :waiver_complete, :done ]
  before_action :hold_at_profile_if_too_old, except: [ :welcome, :start, :done, :stage_headshot ]

  BASE_STEPS = %w[profile travel accommodation health].freeze
  GUARDIAN_STEP = "guardian"
  EMERGENCY_STEP = "emergency"
  WAIVER_STEP = "waiver"
  DOCUMENTS_STEP = "documents"
  REVIEW_STEP = "review"
  # How long a headshot uploaded ahead of submit (#stage_headshot) waits to be
  # attached before it's purged.
  STAGED_HEADSHOT_TTL = 1.day

  def index
    # If all regular onboarding steps are done and participant still needs to sign
    # their portion of the waiver, send them directly to the waiver page (which is
    # exempt from redirect_if_locked) instead of back into the step wizard.
    waiver = @participant_event.consents.find { |c| c.consent_type == "waiver" }
    if all_steps_complete? && !waiver&.participant_portion_signed?
      redirect_to onboarding_waiver_path(event_id: current_event.id)
      return
    end

    if show_welcome?
      redirect_to onboarding_welcome_path(event_id: current_event.id)
      return
    end

    current_step = steps[@participant_event.onboarding_step] || steps.first
    redirect_to onboarding_step_path(step: current_step, event_id: current_event.id)
  end

  # The "what to expect" screen, shown once before the first step.
  def welcome
    @steps = steps
  end

  def start
    @participant_event.update!(onboarding_intro_seen_at: Time.current) if @participant_event.onboarding_intro_seen_at.nil?
    redirect_to onboarding_step_path(step: steps.first, event_id: current_event.id)
  end

  # The "you're registered" screen after submitting: the entry ticket once
  # the registration is confirmed, otherwise what's still outstanding.
  def done
    if @participant_event.withdrawn? || @participant_event.rejected?
      redirect_to dashboard_path
      return
    end

    unless submitted?
      redirect_to onboarding_path(event_id: current_event.id)
      return
    end

    @participant = @participant_event.participant
    @completion = RegistrationCompletionPresenter.new(@participant_event, viewer: :participant)
  end

  def show
    @step = params[:step]

    unless steps.include?(@step)
      redirect_to onboarding_path(event_id: current_event.id), alert: "Invalid step."
      return
    end

    @step_index = steps.index(@step)

    # Prevent skipping ahead - users can only access current step or earlier
    if @step_index > @participant_event.onboarding_step
      current_step = steps[@participant_event.onboarding_step] || steps.first
      redirect_to onboarding_step_path(step: current_step, event_id: current_event.id), alert: "Please complete the current step first."
      return
    end

    @steps = steps
    @current_step = @step
    load_step_data

    render "onboarding/#{@step}"
  end

  def update
    @step = params[:step]

    unless steps.include?(@step)
      redirect_to onboarding_path(event_id: current_event.id), alert: "Invalid step."
      return
    end

    @step_index = steps.index(@step)

    # Handle autosave requests - save without validation or advancing
    if params[:autosave] == "true"
      result = autosave_step_data
      status = result[:success] ? :ok : :unprocessable_content
      return render json: result.merge(saved_at: Time.current.iso8601), status: status
    end

    if save_step_data
      # Held at the profile step (see #hold_at_profile_if_too_old): the rest
      # of the profile saved, but they go no further until staff correct the
      # birthday.
      if @step == "profile" && @participant_event.too_old_for_event?
        redirect_to onboarding_step_path(step: "profile", event_id: current_event.id), notice: "Progress saved."
        return
      end

      # Already submitted, and back for the one step the lock reopened (see
      # #redirect_if_locked). Walking on to the next step would only meet the
      # lock again, so the submission picks up where it stopped.
      return resume_submission if reopened_after_submission?

      advance_to_next_step
      next_step = steps[@participant_event.onboarding_step]

      if next_step
        redirect_to onboarding_step_path(step: next_step, event_id: current_event.id), notice: "Progress saved."
      else
        redirect_to onboarding_step_path(step: REVIEW_STEP, event_id: current_event.id), notice: "All steps complete. Please review your information."
      end
    else
      @steps = steps
      @current_step = @step
      # Only load step data if not already set by save method (preserves user input on error)
      load_step_data unless step_data_loaded?
      flash.now[:alert] ||= "There were some errors with your submission."
      render "onboarding/#{@step}", status: :unprocessable_entity
    end
  end

  def step_data_loaded?
    case @step
    when "travel"
      @travel_inbound.present? && @travel_outbound.present?
    when "profile"
      @participant.present?
    when "accommodation"
      @accommodation.present?
    when "health"
      @medical.present? && @dietary.present? && @accessibility.present?
    when "documents"
      !@documents.nil?
    when ACCOUNTS_STEP
      !@account_modes.nil?
    else
      false
    end
  end

  def waiver
    if Setting.waiver_sending_paused? || current_event.guardian_invites_locked?
      @waiver_paused = true
      return
    end

    ensure_waiver_consent_exists

    @consent = @participant_event.consents.waiver.first

    if @consent.nil? || @consent.failed?
      redirect_to dashboard_path, alert: "Waiver is not ready yet. Please try again later."
      return
    end

    unless @consent.docuseal_participant_slug.present?
      # Waiver creation runs in a background job; show a short auto-refreshing
      # "preparing" state until the signing slug lands (typically a few seconds).
      @waiver_preparing = true
      return
    end

    @signing_url = Docuseal.signing_url(@consent.docuseal_participant_slug, host: @consent.docuseal_host)
  end

  def waiver_complete
    @consent = @participant_event.consents.waiver.first
    # The webhook marks it signed too, but it can land after this redirect and
    # the done screen would ask them to sign again. Pull it from the API now.
    @consent.sync_from_docuseal! if @consent && !@consent.participant_portion_signed?

    pending_docs = @participant_event.pending_custom_documents.select(&:participant_signs?)
    if pending_docs.any?
      redirect_to dashboard_sign_document_path(@participant_event, pending_docs.first),
                  notice: "Waiver signed! A few more documents need your signature."
      return
    end

    redirect_after_submit
  end

  # Fired by the documents step when an embedded DocuSeal form completes (or
  # to retry a failed one). Sync from the API rather than trusting the client.
  def document_signed
    consent = @participant_event.consents.find(params[:consent_id])

    if params[:retry] == "1" && consent.failed?
      consent.update!(status: :pending, failure_reason: nil, docuseal_envelope_id: nil,
                      docuseal_participant_slug: nil, docuseal_guardian_slug: nil)
    else
      consent.sync_from_docuseal!
    end

    redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id)
  end

  # Polled by the documents step while a document is still outstanding.
  #
  # The embedded form's "completed" event is the fast path, but it's a single
  # point of failure: if it never reaches us — the participant signed in the
  # "open in a new tab" window, the iframe's postMessage was dropped, the
  # signature landed while the tab was backgrounded — the page keeps showing
  # "0 of 1 signed" and a dead Continue button until they think to reload.
  # The webhook has usually already updated the consent by then; nothing was
  # telling the open page about it. This lets the page find out on its own.
  def documents_status
    consents = pollable_document_consents
    consents.each { |c| sync_from_docuseal_throttled(c) unless c.participant_portion_signed? }

    render json: {
      signed_consent_ids: consents.select(&:participant_portion_signed?).map { |c| c.id.to_s }.sort
    }
  end

  # Optional documents — waivers for opt-in activities. Adding one is what
  # makes it exist for this participant (and, in turn, for their guardian).
  def add_optional_document
    custom_document = current_event.custom_documents.active.find(params[:custom_document_id])

    unless custom_document.optional? && custom_document.relevant_to?(@participant_event)
      redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id),
                  alert: "That document isn't available to add."
      return
    end

    enrol_in_optional_document(@participant_event, custom_document)

    redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id),
                notice: "\"#{custom_document.name}\" added."
  end

  def withdraw_optional_document
    custom_document = current_event.custom_documents.active.find(params[:custom_document_id])

    unless custom_document.optional?
      redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id),
                  alert: "That document can't be removed."
      return
    end

    if withdraw_from_optional_document(@participant_event, custom_document).nil?
      redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id),
                  alert: "You haven't added \"#{custom_document.name}\"."
      return
    end

    redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id),
                notice: "\"#{custom_document.name}\" removed. You can add it again any time."
  end

  # Fired by the documents step for physical documents: the participant
  # uploads a photo (or scan) of the form they signed on paper.
  def physical_document_upload
    consent = @participant_event.consents.find(params[:consent_id])
    custom_document = consent.custom_document

    unless custom_document&.physical? && custom_document.participant_signs? && !consent.withdrawn?
      redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id), alert: "This document can't be uploaded."
      return
    end

    if consent.signed?
      redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id), notice: "This document is already confirmed."
      return
    end

    error = attach_physical_uploads(consent, params.dig(:consent, :physical_uploads)) do
      consent.mark_physical_uploaded_by_participant!
    end
    if error
      redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id), alert: error
      return
    end

    redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id),
                notice: "\"#{custom_document.name}\" uploaded."
  end

  # Uploads can be swapped out (blurry photo, wrong page) any time before the
  # document is confirmed.
  def remove_physical_upload
    consent = @participant_event.consents.find(params[:consent_id])
    custom_document = consent.custom_document

    unless custom_document&.physical? && custom_document.participant_signs? && !consent.withdrawn?
      redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id), alert: "This document can't be updated."
      return
    end

    unless remove_physical_upload_attachment(consent, params[:upload_id])
      redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id), alert: "This upload can no longer be removed."
      return
    end

    redirect_to onboarding_step_path(step: DOCUMENTS_STEP, event_id: current_event.id), notice: "Upload removed."
  end

  # Fired by the profile step as soon as a headshot is picked, so the photo
  # uploads while the participant fills in the rest of the form. It's checked
  # against the same rules as a submitted photo, but only staged: the signed id
  # goes back into the form, and the photo replaces the current headshot when
  # the profile is submitted (see #assign_staged_headshot).
  #
  # The browser normally uploads the photo straight to storage first and sends
  # only its blob's signed id (`signed_blob_id`), so this request never waits
  # on the bucket. When that direct upload can't happen (no JavaScript module
  # support, storage CORS not set up, a network error) the file itself comes
  # as `headshot`, the way it always has.
  def stage_headshot
    blob = if params[:signed_blob_id].present?
      stage_direct_uploaded_headshot
    else
      stage_posted_headshot
    end
    return unless blob

    # Cleans up a photo that's never submitted. Blob#purge leaves one that's
    # been attached by then alone.
    ActiveStorage::PurgeJob.set(wait: STAGED_HEADSHOT_TTL).perform_later(blob)

    render json: { success: true, signed_id: blob.signed_id(purpose: staged_headshot_purpose, expires_in: STAGED_HEADSHOT_TTL) }
  end

  def complete
    unless all_steps_complete?
      redirect_to onboarding_path(event_id: current_event.id), alert: "Please complete all steps before submitting."
      return
    end

    if (missing = missing_required_accounts).any?
      redirect_to onboarding_step_path(step: ACCOUNTS_STEP, event_id: current_event.id),
                  alert: "Please connect your #{missing.map { |provider| AccountLinking.provider_name(provider) }.to_sentence} account before submitting."
      return
    end

    unless params[:code_of_conduct_accepted] == "1" && params[:code_of_conduct_signature].present?
      redirect_to onboarding_step_path(step: REVIEW_STEP, event_id: current_event.id), alert: "You must accept the Code of Conduct and Safeguarding Policy and provide your signature."
      return
    end

    @participant_event.update!(
      code_of_conduct_accepted_at: Time.current,
      code_of_conduct_signature: params[:code_of_conduct_signature]
    )

    update_user_name_from_participant
    request_um_review
    finish_submission
  end

  private

  # What follows the code of conduct being accepted: the status moves on, the
  # waiver is prepared and the guardian is invited. Also where a submission
  # resumes after the lock reopened a step (see #resume_submission), so
  # everything here has to be safe to run twice.
  def finish_submission
    # An adult has no use for guardian links left over from before their
    # date of birth was corrected. They go before the status is derived: a
    # guardian's emergency contacts count towards an adult's registration,
    # so deriving it first could complete (and confirm by email) someone who
    # is about to be sent back for a contact of their own.
    unless @participant_event.requires_guardian?
      SyncsRegistration.suspended { @participant_event.guardian_participant_events.destroy_all }
    end

    # Submitting is a requirement like any other: a minor moves on to waiting
    # for their guardian, and someone whose signatures are already in is done.
    @participant_event.sync_status!(cause: :submitted)

    if @participant_event.requires_guardian?
      if @participant_event.guardian_participant_events.empty?
        redirect_to onboarding_step_path(step: GUARDIAN_STEP, event_id: current_event.id),
                    alert: "Please add your guardian's details before submitting."
        return
      end

      # The guardian can finish everything, waiver and portal, before the
      # participant hits submit, so accepting the code of conduct just now
      # may have been the last piece.
      if @participant_event.complete?
        redirect_after_submit
      elsif current_event.guardian_invites_locked? || Setting.waiver_sending_paused?
        redirect_after_submit
      elsif waiver_participant_portion_signed?
        # Already signed during the documents step
        send_guardian_invites
        redirect_after_submit
      else
        trigger_minor_waiver
        send_guardian_invites
        redirect_to onboarding_waiver_path(event_id: current_event.id), notice: completion_notice("Almost done! Please sign your waiver, then we'll send it to your guardian.")
      end
    else
      if @participant_event.emergency_contacts.empty?
        redirect_to onboarding_step_path(step: EMERGENCY_STEP, event_id: current_event.id),
                    alert: "Please add at least one emergency contact before submitting."
        return
      end

      @participant_event.safeguarding_info || @participant_event.create_safeguarding_info!

      if current_event.guardian_invites_locked? || Setting.waiver_sending_paused?
        redirect_after_submit
      elsif waiver_participant_portion_signed?
        # Already signed during the documents step. If DocuSeal has finished
        # with it the sync above completed them; if not, its webhook will.
        redirect_after_submit
      else
        trigger_adult_waiver
        redirect_to onboarding_waiver_path(event_id: current_event.id), notice: completion_notice("Almost done! Please sign the waiver to complete your registration.")
      end
    end
  end

  # The lock only applies to these (see #redirect_if_locked), so a request
  # that got past it to save a step is one it reopened.
  def reopened_after_submission?
    @participant_event.code_of_conduct_accepted_at.present? && @participant_event.requires_guardian?
  end

  # A submitted minor has just saved the step they were sent back to. If
  # something is still missing they go there next; otherwise the submission
  # finishes, which is what prepares the waiver and invites a guardian who
  # was only added now.
  def resume_submission
    @participant_event.reload.reset_document_memoisation!

    if (step = missing_step_after_submission)
      redirect_to onboarding_step_path(step: step, event_id: current_event.id),
                  alert: "One part of your registration needs another look before it can be confirmed."
    else
      finish_submission
    end
  end

  def apply_event_brand
    @page_brand = current_event.brand_theme
  end

  def load_participant_event
    participant = current_user.participant
    unless participant
      # Check if an unclaimed participant with this email already exists
      # (e.g., from CSV import). One that belongs to another account never
      # moves, whatever its email says: staff, API keys and guardians can all
      # edit that. This account starts a record of its own instead.
      participant = Participant.unclaimed_with_email(current_user.email, event: current_event)
      participant = current_user.build_participant(participant_attrs_from_oidc) unless participant&.claim!(current_user)
    end

    # Backfill missing fields from OIDC claims for existing participants
    if participant.persisted?
      backfill_participant_from_oidc(participant)
    else
      # Use placeholder values for required fields if OIDC claims are missing
      participant.legal_first_name ||= Participant::NAME_PLACEHOLDER
      participant.legal_last_name ||= Participant::NAME_PLACEHOLDER
      participant.save(validate: false)
    end

    unless current_event
      redirect_to dashboard_path, alert: "Please select an event first."
      return
    end

    @participant_event = ParticipantEvent.find_by(participant: participant, event: current_event) ||
      take_over_invited_registration(participant)
    return if performed?

    unless @participant_event
      # Held invitations don't count: they haven't been sent, so the
      # participant has nothing to act on yet.
      has_invitation = Invitation.where(event: current_event)
                                 .for_email(current_user.email)
                                 .sent
                                 .where("expires_at > ? OR accepted_at IS NOT NULL", Time.current)
                                 .exists?

      unless has_invitation
        redirect_to dashboard_path, alert: "You don't have an invitation for this event."
        return
      end

      # Like an integration's invitation, a birthday already on file that ages
      # them out doesn't block the registration: onboarding holds them at the
      # profile step instead (see #hold_at_profile_if_too_old).
      @participant_event = ParticipantEvent.create!(
        participant: participant,
        event: current_event,
        status: :in_progress,
        onboarding_step: 0,
        skip_age_check: true
      )

      # Apply any group memberships specified at invite time. Arriving by the
      # invitation link has already accepted it (#process_invitation), so the
      # invitation can't be looked up as unaccepted: prefer the one the link
      # carried, then the latest for this address.
      invitation = (@invitation if @invitation&.event_id == current_event.id) ||
        Invitation.where(event: current_event)
                  .for_email(current_user.email)
                  .order(created_at: :desc)
                  .first
      if invitation&.group_ids.present? && current_event.groups_enabled?
        valid_ids = current_event.groups.where(id: invitation.group_ids).pluck(:id)
        valid_ids.each do |gid|
          GroupMembership.find_or_create_by!(group_id: gid, participant_event: @participant_event)
        end
        invitation.accept! unless invitation.accepted?
      end
    end

    return redirect_while_held if @participant_event.onboarding_held?

    # CSV-imported participants start with status "invited" — transition to
    # "in_progress" now that they've actually begun onboarding.
    @participant_event.transition_to!(:in_progress, cause: :started) if @participant_event.invited?
  end

  # The registration this event made when it invited or imported them, if it's
  # still on a record of its own. Opening onboarding is what accepts it, so one
  # they can't start yet, or that staff ended, stays where it is.
  def take_over_invited_registration(participant)
    registration = ParticipantEvent.unclaimed_with_email(current_user.email).where(event: current_event).order(:created_at).first
    return unless registration

    if registration.inactive?
      redirect_to dashboard_path, alert: "Your registration for #{current_event.name} isn't active."
    elsif registration.onboarding_held?
      redirect_while_held
    else
      participant.take_over_registration!(registration)
    end
  end

  def redirect_while_held
    redirect_to dashboard_path, alert: "Registration for #{current_event.name} isn't open yet. We'll email you as soon as it is."
  end

  def load_step_data
    case @step
    when "profile"
      @participant = @participant_event.participant
      load_identity_correction
    when "travel"
      @travel_inbound = @participant_event.travel_inbound || @participant_event.travels.build(direction: "inbound")
      @travel_inbound.travel_legs.build(position: 0) if @travel_inbound.travel_legs.empty?
      @travel_outbound = @participant_event.travel_outbound || @participant_event.travels.build(direction: "outbound")
      @travel_outbound.travel_legs.build(position: 0) if @travel_outbound.travel_legs.empty?
      @default_inbound_date = current_event.local_start_date&.strftime("%Y-%m-%d")
      @default_outbound_date = current_event.local_end_date&.strftime("%Y-%m-%d")
    when "accommodation"
      @accommodation = @participant_event.accommodation || @participant_event.build_accommodation
    when "health"
      @medical = @participant_event.medical || @participant_event.build_medical
      @dietary = @participant_event.dietary || @participant_event.build_dietary
      @accessibility = @participant_event.accessibility || @participant_event.build_accessibility
    when "guardian"
      @guardian_participant_events = @participant_event.guardian_participant_events.includes(:guardian)
      @existing_gpe = @guardian_participant_events.first
      @guardian = @existing_gpe&.guardian || Guardian.new
    when "emergency"
      load_emergency_step_data
    when ACCOUNTS_STEP
      load_accounts_step_data
    when "documents"
      load_documents_step_data
    when "review"
      load_all_step_data
    end
  end

  def load_all_step_data
    @participant = @participant_event.participant
    @travel_inbound = @participant_event.travel_inbound&.tap { |t| t.travel_legs.load }
    @travel_outbound = @participant_event.travel_outbound&.tap { |t| t.travel_legs.load }
    @accommodation = @participant_event.accommodation
    @medical = @participant_event.medical
    @dietary = @participant_event.dietary
    @accessibility = @participant_event.accessibility
    @guardians = @participant_event.guardian_participant_events.includes(:guardian)
    @emergency_contacts = @participant_event.emergency_contacts.by_priority
    load_accounts_step_data if current_event.account_linking_step?
  end

  def save_step_data
    case @step
    when "profile"
      load_identity_correction
      # A double-submitted profile attaches the same staged headshot twice.
      # Locking the row makes the second submit wait, then see the first's
      # attachment and reuse it instead of inserting a duplicate.
      Participant.transaction do
        @participant_event.participant.lock!
        save_profile_step
      end
    when "travel"
      save_travel_data
    when "accommodation"
      save_accommodation_data
    when "health"
      save_health_data
    when "guardian"
      save_guardian_data
    when "emergency"
      save_emergency_data
    when ACCOUNTS_STEP
      save_accounts_step
    when "documents"
      save_documents_step
    when "review"
      true
    end
  end

  def save_profile_step
    birthday_locked = @participant_event.too_old_for_event?
    @participant = assign_profile_attributes(profile_params)
    unless assign_staged_headshot(@participant)
      flash.now[:alert] = "Your new headshot expired before it was saved. Please choose it again."
      return false
    end
    if profile_params[:tshirt_size].blank?
      flash.now[:alert] = "Please select a t-shirt size"
      return false
    end
    # The profile form has no error summary, so say what was actually wrong.
    unless @participant.save
      flash.now[:alert] = @participant.errors.full_messages.to_sentence
      return false
    end

    # Saved even so: it's what they told us. From here the birthday is
    # locked and they can only ask staff to correct it. Someone already
    # held can still save the rest of their profile (see #update).
    if !birthday_locked && @participant_event.too_old_for_event?
      flash.now[:alert] = "You will be 19 or older during this event, so you can't continue registering."
      return false
    end

    true
  end

  def autosave_step_data
    case @step
    when "profile"
      # Never re-attach the headshot on autosave. The browser resends the file
      # field on every save, so attaching here would purge and recreate the
      # attachment each time — two overlapping autosaves then deadlock deleting
      # the same active_storage_attachments row. The photo is attached on submit.
      #
      # Autosave never ages someone out either: a date field reports the year
      # as it's typed ("0002", "0020", "0200"), and saving one of those would
      # lock the birthday mid-keystroke. Submitting the form saves it.
      participant = assign_profile_attributes(profile_params.except(:headshot))
      participant.restore_attributes([ :date_of_birth ]) if participant.date_of_birth_changed? && @participant_event.too_old_for_event?
      autosave_record(participant, {})
    when "travel"
      autosave_travel_data
    when "accommodation"
      accommodation = @participant_event.accommodation || @participant_event.build_accommodation
      persist_autosave_records([ [ accommodation, accommodation_params, "Accommodation" ] ])
    when "health"
      medical = @participant_event.medical || @participant_event.build_medical
      dietary = @participant_event.dietary || @participant_event.build_dietary
      accessibility = @participant_event.accessibility || @participant_event.build_accessibility
      persist_autosave_records([
        [ medical, health_record_params(medical, health_medical_params), "Medical information" ],
        [ dietary, health_record_params(dietary, health_dietary_params), "Dietary information" ],
        [ accessibility, health_record_params(accessibility, health_accessibility_params), "Accessibility information" ]
      ])
    when "guardian"
      autosave_guardian_data
    when "emergency"
      if params["[emergency_contacts]"].present?
        persist_autosave_records([ [ @participant_event, emergency_contacts_params, "Emergency contacts" ] ])
      else
        autosave_success
      end
    else
      autosave_success
    end
  end

  def autosave_record(record, attributes, label: nil)
    return { success: true, errors: [] } if record.update(attributes)

    errors = record.errors.full_messages
    errors = errors.map { |error| "#{label}: #{error}" } if label
    { success: false, errors: errors }
  end

  def persist_autosave_records(records)
    records.each { |record, attributes, _label| record.assign_attributes(attributes) }
    valid = records.map { |record, _attributes, _label| record.valid? }.all?

    unless valid
      errors = records.flat_map do |record, _attributes, label|
        autosave_record_errors(record, label)
      end
      return { success: false, errors: errors }
    end

    ActiveRecord::Base.transaction do
      records.each { |record, _attributes, _label| record.save! }
    end

    autosave_success
  end

  # Saves records one at a time in a single transaction, so a later record can
  # depend on an earlier one's id. Pass a lambda for a record that has to be
  # built after the records before it are saved. The first failure rolls back.
  def persist_autosave_records_in_order(records)
    errors = nil

    ActiveRecord::Base.transaction do
      records.each do |record, attributes, label|
        record = record.call if record.respond_to?(:call)
        record.assign_attributes(attributes)
        next if record.save

        errors = autosave_record_errors(record, label)
        raise ActiveRecord::Rollback
      end
    end

    errors ? { success: false, errors: errors } : autosave_success
  end

  def autosave_record_errors(record, label)
    errors = record.errors.full_messages.map { |error| "#{label}: #{error}" }

    if record.is_a?(Travel)
      record.travel_legs.each_with_index do |leg, index|
        direction = record.inbound? ? "Arrival" : "Departure"
        errors.concat(leg.errors.full_messages.map { |error| "#{direction} flight leg #{index + 1}: #{error}" })
      end
    end

    errors
  end

  def autosave_success(pending: [])
    { success: true, errors: [], pending: pending }
  end

  def autosave_travel_data
    inbound = @participant_event.travel_inbound || @participant_event.travels.build(direction: "inbound")
    outbound = @participant_event.travel_outbound || @participant_event.travels.build(direction: "outbound")

    inbound_params = travel_params(:inbound)
    outbound_params = travel_params(:outbound)

    # Skip legs if not plane mode
    inbound_params.delete(:travel_legs_attributes) if inbound_params[:mode] != "plane"
    outbound_params.delete(:travel_legs_attributes) if outbound_params[:mode] != "plane"

    pending = []
    pending << "new_flight_legs" if new_flight_legs_present?(inbound_params) || new_flight_legs_present?(outbound_params)

    # For autosave, only update existing legs (those with IDs) to prevent duplicates.
    # New legs without IDs will only be created on final form submission.
    filter_new_legs!(inbound_params)
    filter_new_legs!(outbound_params)

    # Convert manual wall-clock leg times to UTC using their picked/airport timezone
    normalize_leg_times!(inbound_params)
    normalize_leg_times!(outbound_params)

    result = persist_autosave_records([
      [ inbound, inbound_params, "Arrival travel" ],
      [ outbound, outbound_params, "Departure travel" ]
    ])
    result[:pending] = pending
    result
  end

  def new_flight_legs_present?(travel_params)
    travel_params[:travel_legs_attributes]&.values&.any? do |leg_attrs|
      leg_attrs[:id].blank? && leg_attrs[:_destroy] != "1" &&
        leg_attrs.except(:id, :position, :_destroy).values.any?(&:present?)
    end
  end

  def filter_new_legs!(travel_params)
    return unless travel_params[:travel_legs_attributes].present?

    travel_params[:travel_legs_attributes] = travel_params[:travel_legs_attributes].select do |_index, leg_attrs|
      leg_attrs[:id].present? || leg_attrs[:_destroy].present?
    end
  end

  def autosave_guardian_data
    guardian_attrs = {
      legal_first_name: params[:guardian_first_name],
      legal_last_name: params[:guardian_last_name],
      email: params[:guardian_email],
      phone: params[:guardian_phone]
    }

    # Skip autosave if guardian phone matches participant phone
    if guardian_attrs[:phone].present? && @participant_event.participant.phone.present?
      guardian_phone_e164 = PhoneNormalizer.normalize(guardian_attrs[:phone])
      if guardian_phone_e164 && guardian_phone_e164 == @participant_event.participant.phone
        return { success: false, errors: [ "Guardian phone number cannot be the same as the participant's phone number." ] }
      end
    end

    # Same for the email: half-typed addresses pass through here on every
    # keystroke, so this stays silent and lets the submit path do the telling.
    if guardian_email_matches_participant?(guardian_attrs[:email])
      return { success: false, errors: [ "Guardian email address cannot be the same as the participant's email address." ] }
    end

    relationship = params[:guardian_relationship]
    relationship = params[:guardian_relationship_other] if relationship == "Other"

    existing_gpe = @participant_event.guardian_participant_events.first
    # As on submit: asked for before the lookup.
    if existing_gpe.nil? && guardian_attrs[:phone].blank?
      return { success: false, errors: [ "Please enter your guardian's phone number." ] }
    end

    if existing_gpe
      guardian = existing_gpe.guardian

      if guardian_shared?(guardian)
        unless guardian_details_match?(guardian, guardian_attrs)
          return { success: false, errors: [ SHARED_GUARDIAN_MISMATCH_MESSAGE ] }
        end

        return persist_autosave_records([
          [ existing_gpe, { relationship: relationship }, "Guardian relationship" ]
        ])
      end

      if guardian_autosave_email_locked?(guardian, guardian_attrs[:email])
        return { success: false, errors: [ GUARDIAN_EMAIL_LOCKED_MESSAGE ] }
      end

      persist_autosave_records([
        [ guardian, guardian_attrs, "Guardian" ],
        [ existing_gpe, { relationship: relationship }, "Guardian relationship" ]
      ])
    else
      guardians = guardians_with_email(guardian_attrs[:email])

      if guardians.any?
        guardian = guardians.find { |candidate| guardian_details_match?(candidate, guardian_attrs, phone_required: true) }
        unless guardian
          return { success: false, errors: [ SHARED_GUARDIAN_MISMATCH_MESSAGE ] }
        end

        gpe = @participant_event.guardian_participant_events.build(guardian: guardian, relationship: relationship)
        persist_autosave_records([ [ gpe, {}, "Guardian relationship" ] ])
      else
        guardian = Guardian.new
        # The link validates guardian_id, which a new guardian only has once
        # saved, so the link is built after the guardian rather than alongside it.
        persist_autosave_records_in_order([
          [ guardian, guardian_attrs, "Guardian" ],
          [ -> { @participant_event.guardian_participant_events.build(guardian: guardian, relationship: relationship) }, {}, "Guardian relationship" ]
        ])
      end
    end
  end

  GUARDIAN_EMAIL_LOCKED_MESSAGE = "This guardian's email cannot be changed here after access or consent was issued. Please ask event staff to correct it.".freeze
  SHARED_GUARDIAN_MISMATCH_MESSAGE = "We couldn't save these guardian details. Please check the name, email address and phone number, or ask event staff for help.".freeze

  # Guardian rows are shared: two siblings registering with the same parent
  # link to one row, and that row's contact details are what the portal centre
  # verifies ownership against. Typing a guardian's email proves nothing about
  # being that guardian, so onboarding may only rewrite a row that is linked to
  # this registration alone. Anyone else's row is linked to as-is, and only
  # when the typed details agree with what is already on file.
  def guardian_shared?(guardian)
    guardian.linked_outside?(@participant_event)
  end

  # A guardian can have a row for more than one event (see
  # Guardian.only_on_event), and an older one may be out of date. This event's
  # rows come first, then the oldest.
  def guardians_with_email(email)
    return [] if email.blank?

    on_this_event = GuardianParticipantEvent.joins(:participant_event)
      .where(participant_events: { event_id: @participant_event.event_id }).select(:guardian_id)
    guardians = Guardian.where("LOWER(email) = ?", email.to_s.strip.downcase).order(:created_at)
    guardians.where(id: on_this_event) + guardians.where.not(id: on_this_event)
  end

  # phone_required: for a guardian this registration isn't linked to yet. The
  # number on file has to be typed too, or a name and an email would be enough
  # to link to someone else's guardian. Once linked, the form leaves a shared
  # guardian's number out, so a blank one only means it wasn't retyped.
  def guardian_details_match?(guardian, attrs, phone_required: false)
    return false unless guardian.email.to_s.strip.casecmp?(attrs[:email].to_s.strip)
    return false unless guardian.legal_first_name.to_s.strip.casecmp?(attrs[:legal_first_name].to_s.strip)
    return false unless guardian.legal_last_name.to_s.strip.casecmp?(attrs[:legal_last_name].to_s.strip)
    return !phone_required || guardian.phone.blank? if attrs[:phone].blank?

    PhoneNormalizer.normalize(attrs[:phone]) == PhoneNormalizer.normalize(guardian.phone)
  end

  def guardian_autosave_email_locked?(guardian, requested_email)
    return false if guardian.email.to_s.strip.casecmp?(requested_email.to_s.strip)

    links = guardian.guardian_participant_events
    access_issued = links.where.not(invite_token_sent_at: nil)
      .or(links.where.not(invite_last_used_at: nil))
      .exists?
    consent_recorded = links.where.not(accepted_at: nil)
      .or(links.where.not(completed_at: nil))
      .or(links.where.not(participant_info_reviewed_at: nil))
      .or(links.where.not(emergency_medical_consent: nil))
      .or(links.where.not(otc_medication_consent: nil))
      .or(links.where.not(media_permission: nil))
      .or(links.where.not(photo_permission: nil))
      .or(links.where.not(travel_permission: nil))
      .or(links.where.not(status: "pending"))
      .exists?

    access_issued || consent_recorded || Consent.where(guardian_participant_event_id: links.select(:id)).exists?
  end

  def save_travel_data
    @travel_inbound = @participant_event.travel_inbound || @participant_event.travels.build(direction: "inbound")
    @travel_outbound = @participant_event.travel_outbound || @participant_event.travels.build(direction: "outbound")

    inbound_params = travel_params(:inbound)
    outbound_params = travel_params(:outbound)

    errors = []

    errors << "Please choose the status of your arrival travel" if inbound_params[:arrangement_status].blank?
    errors << "Please choose the status of your departure travel" if outbound_params[:arrangement_status].blank?

    # Skip saving legs if not plane mode
    if inbound_params[:mode] != "plane"
      inbound_params.delete(:travel_legs_attributes)
    end
    if outbound_params[:mode] != "plane"
      outbound_params.delete(:travel_legs_attributes)
    end

    # Convert manual wall-clock leg times to UTC using their picked/airport timezone
    normalize_leg_times!(inbound_params)
    normalize_leg_times!(outbound_params)

    # Assign all attributes including travel_legs_attributes for proper nested handling
    @travel_inbound.assign_attributes(inbound_params)
    @travel_outbound.assign_attributes(outbound_params)

    # Declaring the airline UM service requires proof of the booking — this is a
    # hard blocker so unverifiable "I'm under 18 so I'm a UM" claims can't proceed.
    um_declared = um_declared_in?(inbound_params) || um_declared_in?(outbound_params)
    if um_declared && params[:um_proof].blank? && !@participant_event.um_proof.attached?
      errors << "Unaccompanied minor: please upload proof of your UM booking with the airline (e.g. a booking confirmation showing the unaccompanied minor service)"
    end

    if um_declared && params[:um_proof].present? && (proof_error = um_proof_error(params[:um_proof]))
      errors << proof_error
    end

    if errors.any?
      flash.now[:alert] = errors.join(". ")
      return false
    end

    inbound_saved = false
    outbound_saved = false
    Travel.transaction do
      if @travel_inbound.valid? && @travel_outbound.valid?
        @travel_inbound.save!
        @travel_outbound.save!
        inbound_saved = outbound_saved = true
      else
        raise ActiveRecord::Rollback
      end
    end

    if inbound_saved && outbound_saved && um_declared && params[:um_proof].present?
      proof = params[:um_proof]
      @participant_event.um_proof.attach(
        io: proof.tempfile, filename: proof.original_filename, content_type: sniffed_upload_content_type(proof), identify: false
      )
      # New evidence always goes back through review, even if previously decided.
      @participant_event.update!(um_status: :pending, um_verified_at: nil, um_verified_by: nil)
    end

    unless inbound_saved && outbound_saved
      errors << "Arrival travel: #{@travel_inbound.errors.full_messages.join(', ')}" if @travel_inbound.errors.any?
      errors << "Departure travel: #{@travel_outbound.errors.full_messages.join(', ')}" if @travel_outbound.errors.any?
      @travel_inbound.travel_legs.each_with_index do |leg, i|
        errors << "Arrival flight leg #{i + 1}: #{leg.errors.full_messages.join(', ')}" if leg.errors.any?
      end
      @travel_outbound.travel_legs.each_with_index do |leg, i|
        errors << "Departure flight leg #{i + 1}: #{leg.errors.full_messages.join(', ')}" if leg.errors.any?
      end
      flash.now[:alert] = errors.join(". ")
    end

    inbound_saved && outbound_saved
  end

  # Checked from the file itself, as PhysicalDocumentUploads does: staff open
  # what is attached here as an image or a PDF.
  def um_proof_error(file)
    return "Unaccompanied minor: please upload the proof of your booking as a file" unless file.is_a?(ActionDispatch::Http::UploadedFile)
    return "Unaccompanied minor: your proof of booking must be less than 25MB" if file.size > ParticipantEvent::UM_PROOF_MAX_BYTES

    content_type = sniffed_upload_content_type(file)
    if !content_type.in?(ParticipantEvent::UM_PROOF_CONTENT_TYPES) || (content_type == "application/pdf" && !valid_pdf_upload?(file))
      "Unaccompanied minor: your proof of booking must be a photo (JPEG, PNG, WebP, HEIC) or a PDF"
    end
  end

  def um_declared_in?(travel_params)
    travel_params[:arrangement_status] == "confirmed" &&
      travel_params[:mode] == "plane" &&
      ActiveRecord::Type::Boolean.new.cast(travel_params[:is_unaccompanied_minor])
  end

  def validate_travel_mode_fields(params, direction)
    errors = []
    mode = params[:mode]

    case mode
    when "plane"
      legs = params[:travel_legs_attributes]&.values || []
      if legs.empty? || legs.all? { |leg| leg[:flight_code].blank? && leg[:departure_airport].blank? }
        errors << "#{direction}: Please enter at least one flight with flight code or airports"
      else
        legs.each_with_index do |leg, i|
          next if leg[:_destroy] == "1"
          leg_errors = []
          leg_errors << "flight code" if leg[:flight_code].blank?
          leg_errors << "departure airport" if leg[:departure_airport].blank?
          leg_errors << "arrival airport" if leg[:arrival_airport].blank?
          leg_errors << "departure time" if leg[:departure_time].blank?
          leg_errors << "arrival time" if leg[:arrival_time].blank?
          if leg_errors.any?
            errors << "#{direction} flight #{i + 1}: Please enter #{leg_errors.join(', ')}"
          end
        end
      end
    when "train"
      leg_errors = []
      leg_errors << "departure station" if params[:train_departure_station].blank?
      leg_errors << "arrival station" if params[:train_arrival_station].blank?
      if direction == "Arrival"
        leg_errors << "arrival time" if params[:arrival_time].blank?
      else
        leg_errors << "departure time" if params[:departure_time].blank?
      end
      if leg_errors.any?
        errors << "#{direction} train: Please enter #{leg_errors.join(', ')}"
      end
    when "bus"
      leg_errors = []
      leg_errors << "departure location" if params[:bus_departure_location].blank?
      leg_errors << "arrival location" if params[:bus_arrival_location].blank?
      leg_errors << "departure time" if params[:departure_time].blank?
      leg_errors << "arrival time" if params[:arrival_time].blank?
      if leg_errors.any?
        errors << "#{direction} bus: Please enter #{leg_errors.join(', ')}"
      end
    when "car"
      leg_errors = []
      leg_errors << "origin/destination address" if params[:origin_address].blank?
      if direction == "Arrival"
        leg_errors << "expected arrival time" if params[:expected_arrival_time].blank?
      else
        leg_errors << "departure time" if params[:departure_time].blank?
      end
      if leg_errors.any?
        errors << "#{direction} car: Please enter #{leg_errors.join(', ')}"
      end
    when "other"
      if params[:other_details].blank?
        errors << "#{direction}: Please describe your travel arrangements"
      end
    end

    errors
  end

  def save_accommodation_data
    @accommodation = @participant_event.accommodation || @participant_event.build_accommodation
    @accommodation.assign_attributes(accommodation_params)

    # Validate required fields
    gender_base = accommodation_params[:gender_base]
    is_transgender = ActiveRecord::Type::Boolean.new.cast(accommodation_params[:is_transgender])

    if gender_base.blank?
      flash.now[:alert] = "Please select your gender identity"
      return false
    end

    # Require preferred roommate genders for non-binary/trans identities
    if gender_base == "non_binary" || is_transgender
      if accommodation_params[:preferred_roommate_genders].blank? || accommodation_params[:preferred_roommate_genders].reject(&:blank?).empty?
        flash.now[:alert] = "Please select which gender(s) you'd like to be paired with"
        return false
      end
    end

    @accommodation.save
  end

  def save_health_data
    @medical = @participant_event.medical || @participant_event.build_medical
    @dietary = @participant_event.dietary || @participant_event.build_dietary
    @accessibility = @participant_event.accessibility || @participant_event.build_accessibility

    records = [
      [ @medical, health_record_params(@medical, health_medical_params), "Medical information" ],
      [ @dietary, health_record_params(@dietary, health_dietary_params), "Dietary information" ],
      [ @accessibility, health_record_params(@accessibility, health_accessibility_params), "Accessibility information" ]
    ]

    records.each { |record, attributes, _label| record.assign_attributes(attributes) }
    unless records.all? { |record, _attributes, _label| record.valid? }
      flash.now[:alert] = records.flat_map { |record, _attributes, label|
        record.errors.full_messages.map { |error| "#{label}: #{error}" }
      }.to_sentence
      return false
    end

    ActiveRecord::Base.transaction { records.each { |record, _attributes, _label| record.save! } }
    true
  end

  def save_guardian_data
    guardian_attrs = {
      legal_first_name: params[:guardian_first_name],
      legal_last_name: params[:guardian_last_name],
      email: params[:guardian_email],
      phone: params[:guardian_phone]
    }

    relationship = params[:guardian_relationship]
    relationship = params[:guardian_relationship_other] if relationship == "Other"

    if guardian_attrs[:email].blank? || guardian_attrs[:legal_first_name].blank?
      return true
    end

    # Ensure guardian phone is not the same as the participant's phone
    if guardian_attrs[:phone].present? && @participant_event.participant.phone.present?
      guardian_phone_e164 = PhoneNormalizer.normalize(guardian_attrs[:phone])
      if guardian_phone_e164 && guardian_phone_e164 == @participant_event.participant.phone
        flash.now[:alert] = "Guardian phone number cannot be the same as the participant's phone number."
        return false
      end
    end

    # Ensure guardian email is not the same as the participant's email
    if guardian_email_matches_participant?(guardian_attrs[:email])
      flash.now[:alert] = "Guardian email address cannot be the same as the participant's email address."
      return false
    end

    existing_gpe = @participant_event.guardian_participant_events.first

    if existing_gpe
      guardian = existing_gpe.guardian

      # See guardian_shared?: a row other registrations link to is never
      # rewritten from here, and the typed details have to match it.
      if guardian_shared?(guardian)
        unless guardian_details_match?(guardian, guardian_attrs)
          flash.now[:alert] = SHARED_GUARDIAN_MISMATCH_MESSAGE
          return false
        end

        return existing_gpe.update(relationship: relationship)
      end

      if guardian_autosave_email_locked?(guardian, guardian_attrs[:email])
        flash.now[:alert] = GUARDIAN_EMAIL_LOCKED_MESSAGE
        return false
      end

      guardian.assign_attributes(guardian_attrs)

      if guardian.save
        existing_gpe.relationship = relationship
        if guardian.email_previously_changed?
          # A guardian who hasn't finished gets a fresh token, so the link
          # already sent to the old address stops working.
          existing_gpe.completed? ? existing_gpe.update!(invite_token_sent_at: nil) : existing_gpe.revoke_invite_token!
        end
        existing_gpe.save
      else
        false
      end
    else
      # Asked for before the lookup, so the answer is the same whether or not
      # the guardian is already in Attend.
      if guardian_attrs[:phone].blank?
        flash.now[:alert] = "Please enter your guardian's phone number."
        return false
      end

      guardians = guardians_with_email(guardian_attrs[:email])

      if guardians.any?
        guardian = guardians.find { |candidate| guardian_details_match?(candidate, guardian_attrs, phone_required: true) }
        unless guardian
          flash.now[:alert] = SHARED_GUARDIAN_MISMATCH_MESSAGE
          return false
        end
      else
        guardian = Guardian.new(guardian_attrs)
        return false unless guardian.save
      end

      gpe = @participant_event.guardian_participant_events.create(guardian: guardian, relationship: relationship)
      gpe.persisted?
    end
  end

  def guardian_email_matches_participant?(email)
    return false if email.blank?

    participant_email = @participant_event.participant.email
    return false if participant_email.blank?

    email.strip.downcase == participant_email.strip.downcase
  end

  # Not the email: it's the one on their Hack Club account, which is the only
  # place that checks it is theirs (see User#sync_email_to_participant).
  def profile_params
    permitted = params.fetch(:participant, {}).permit(
      :legal_first_name, :legal_last_name, :preferred_name,
      :phone, :date_of_birth,
      :pronouns, :address_line_1, :address_line_2, :city,
      :state, :postal_code, :country_of_residence, :tshirt_size,
      :headshot, :engagement_preference, :engagement_notes
    )
    # A photo picked ahead of submit arrives as staged_headshot instead.
    uploaded_files_only(permitted, :headshot)
  end

  # A birthday that ages the participant out is locked: changing it to one
  # that doesn't would let anyone past the age limit by retyping a year, so
  # it goes through staff as a change request instead. So is the birthday on
  # a registration that has been submitted: the profile step can come back
  # for a missing name, and a new birthday there could make a minor an adult
  # and drop the guardian their registration was submitted with. The profile
  # is one record for every event, so a registration submitted or signed
  # somewhere else locks the birthday and legal name here as well. The lock is
  # applied to the attribute rather than the param keys, because Rails also
  # accepts a date as date_of_birth(1i), (2i) and (3i).
  def assign_profile_attributes(attributes)
    participant = @participant_event.participant
    locked = locked_identity_fields
    participant.assign_attributes(attributes)
    participant.restore_attributes(locked)
    participant
  end

  def locked_identity_fields
    @locked_identity_fields ||= begin
      participant = @participant_event.participant
      if @participant_event.code_of_conduct_accepted_at.present? || participant.identity_relied_on_outside?(@participant_event)
        participant.identity_fields_on_file
      elsif @participant_event.too_old_for_event?
        [ :date_of_birth ]
      else
        []
      end
    end
  end
  helper_method :locked_identity_fields

  # Attaches a headshot uploaded ahead of submit by #stage_headshot. A photo
  # sent with the form itself (the early upload failed, or there's no
  # JavaScript) wins. Returns false when the staged photo has expired.
  def assign_staged_headshot(participant)
    return true if params[:staged_headshot].blank? || profile_params[:headshot].present?

    blob = ActiveStorage::Blob.find_signed(params[:staged_headshot], purpose: staged_headshot_purpose)
    return false unless blob

    participant.headshot = blob
    # Checked when it was staged; no need to read it back from storage again.
    participant.trust_decoded_image(blob)
    # Carried back into the form if something else stops the save, so the
    # photo doesn't have to be picked again.
    @staged_headshot_id = params[:staged_headshot]
    true
  end

  # A photo the browser already put in storage. The same checks as a posted
  # file, run against the stored bytes; one that fails is deleted again.
  def stage_direct_uploaded_headshot
    blob = find_direct_uploaded_blob(params[:signed_blob_id])
    return render_staged_headshot_error("That upload has expired. Please choose the photo again.") unless blob

    # What the bytes are, not what the browser called them: the same sniff a
    # posted file gets when Active Storage stores it.
    blob.identify
    if (error = headshot_error(blob))
      discard_direct_upload(blob)
      return render_staged_headshot_error(error)
    end

    blob
  end

  def stage_posted_headshot
    file = params[:headshot]
    return render_staged_headshot_error("Please choose a photo.") unless file.is_a?(ActionDispatch::Http::UploadedFile)

    if (error = headshot_error(file))
      return render_staged_headshot_error(error)
    end

    # Validation read the file, so upload it from the start.
    file.tempfile.rewind
    ActiveStorage::Blob.create_and_upload!(io: file.tempfile, filename: file.original_filename, content_type: file.content_type)
  end

  # A throwaway participant runs the model's headshot checks (type, size,
  # whether it decodes) without touching the real record. Only the first
  # problem is shown: a text file is both the wrong type and unreadable.
  def headshot_error(attachable)
    Participant.new(headshot: attachable).tap(&:validate).errors.full_messages_for(:headshot).first
  end

  def render_staged_headshot_error(error)
    render json: { success: false, error: error }, status: :unprocessable_content
    nil
  end

  # Ties a staged headshot to the participant who uploaded it.
  def staged_headshot_purpose
    "onboarding_headshot:#{@participant_event.participant_id}"
  end

  # Someone 19 or older by the end of the event can't attend. Their birthday
  # may have come from an integration's invitation (see
  # ParticipantEvent#skip_age_check) or from their own profile. Either way
  # they stay on the profile step, where they can ask staff to correct it.
  def hold_at_profile_if_too_old
    return unless @participant_event.too_old_for_event?
    # Only the profile step itself is exempt; the step is a path segment on
    # these two routes, so a query string can't borrow it on another action.
    return if %w[show update].include?(action_name) && params[:step] == "profile"

    redirect_to onboarding_step_path(step: "profile", event_id: current_event.id)
  end

  # The newest identity correction, so the profile step can say whether one
  # is already with staff or what staff asked for.
  def load_identity_correction
    @identity_correction = @participant_event.registration_change_requests
      .signed_identity
      .where(requested_by: current_user)
      .order(created_at: :desc)
      .first
  end

  def travel_params(direction)
    params.fetch("travel_#{direction}", {}).permit(
      :arrangement_status, :mode, :carrier, :flight_number, :departure_city, :departure_time,
      :arrival_city, :arrival_time, :needs_pickup, :notes, :is_unaccompanied_minor,
      :train_departure_station, :train_arrival_station,
      :bus_departure_location, :bus_arrival_location,
      :origin_address, :expected_arrival_time, :other_details, :visa_status,
      travel_legs_attributes: [ :id, :position, :flight_code, :departure_airport, :arrival_airport,
                               :departure_time, :departure_time_zone, :arrival_time, :arrival_time_zone, :confirmation_code, :_destroy ]
    )
  end

  def accommodation_params
    params.fetch(:accommodation, {}).permit(
      :gender_identity, :gender_identity_other, :gender_base, :is_transgender, :roommate_preferences, :roommate_exclusions,
      preferred_roommate_genders: []
    )
  end

  def health_medical_params
    health_scope_params(:medical, :allergies, :medical_conditions, :medications,
                        :allergy_severity, :emergency_action_plan, :additional_notes, :has_anaphylaxis_risk,
                        :requires_refrigeration, :section_response, :clear_details)
  end

  def health_dietary_params
    permitted = health_scope_params(:dietary, :diet_type, :intolerances, :life_threatening_allergies,
                                    :notes, :cross_contamination_risk, :section_response, :clear_details)
    # Convert empty string to nil for enum field
    permitted[:diet_type] = nil if permitted[:diet_type].blank?
    permitted
  end

  def health_accessibility_params
    health_scope_params(:accessibility,
      :has_adhd, :has_dyslexia, :has_autism, :neurodivergent_notes,
      :uses_wheelchair, :step_free_required, :needs_large_print,
      :needs_captioning, :needs_sign_language, :other_needs, :mobility_needs,
      :sensory_needs, :communication_needs, :religious_practices,
      :distance_limitations, :unavailable_times, :light_sensitivity,
      :noise_sensitivity, :prayer_space_required, :requires_private_space,
      :strobe_sensitivity, :section_response, :clear_details
    )
  end

  def health_scope_params(scope, *keys)
    nested = params.fetch(scope, {})
    return nested.permit(*keys) if nested.present?

    params.permit(*keys)
  end

  def health_record_params(record, attributes)
    values = attributes.to_h.symbolize_keys
    clear = ActiveModel::Type::Boolean.new.cast(values.delete(:clear_details))
    # A series that hides the privacy notes offers no private follow-up, so a
    # new "private" answer is ignored; one already saved is kept.
    if values[:section_response] == "private" && current_event.hide_privacy_notes? && !record.section_response_private?
      values.delete(:section_response)
    end
    if values[:section_response] == "nothing_to_add" && clear
      record.class.health_section_detail_fields.each do |field|
        values[field] = record.class.health_section_boolean_fields.include?(field) ? false : nil
      end
    end
    values
  end

  def load_emergency_step_data
    @participant = @participant_event.participant
    @safeguarding_info = @participant_event.safeguarding_info || @participant_event.build_safeguarding_info
    @emergency_contacts = @participant_event.emergency_contacts.by_priority.to_a
    @emergency_contacts << @participant_event.emergency_contacts.build(priority: 1) if @emergency_contacts.empty?
  end

  def save_emergency_data
    errors = []

    ActiveRecord::Base.transaction do
      safeguarding_info = @participant_event.safeguarding_info || @participant_event.build_safeguarding_info

      unless safeguarding_info.save
        errors << "Safeguarding info: #{safeguarding_info.errors.full_messages.join(', ')}"
        raise ActiveRecord::Rollback
      end

      unless @participant_event.update(emergency_contacts_params)
        errors << "Emergency contacts: #{@participant_event.errors.full_messages.join(', ')}"
        raise ActiveRecord::Rollback
      end

      if @participant_event.emergency_contacts.reload.empty?
        errors << "Please add at least one emergency contact"
        raise ActiveRecord::Rollback
      end

      return true
    end

    load_emergency_step_data
    flash.now[:alert] = errors.join(". ")
    false
  end

  def emergency_contacts_params
    # form_with url: wraps fields_for names in brackets, so the key is literally "[emergency_contacts]"
    raw_contacts = params["[emergency_contacts]"]
    return {} if raw_contacts.blank?

    permitted_contacts = {}
    raw_contacts.each do |index, contact_params|
      permitted_contacts[index] = contact_params.permit(
        :id, :name, :phone, :email, :relationship, :priority, :_destroy
      )
    end

    { emergency_contacts_attributes: permitted_contacts }
  end

  def steps
    @steps_list ||= begin
      s = BASE_STEPS.dup
      s.delete("travel") unless current_event.travel_enabled?
      s.delete("accommodation") unless current_event.accommodation_enabled?
      if @participant_event.requires_guardian?
        s << GUARDIAN_STEP
      else
        s << EMERGENCY_STEP
      end
      s << ACCOUNTS_STEP if current_event.account_linking_step?
      s << DOCUMENTS_STEP
      s << REVIEW_STEP
      s
    end
  end

  def advance_to_next_step
    next_step_index = @step_index + 1
    if next_step_index < steps.length && next_step_index > @participant_event.onboarding_step
      @participant_event.update!(onboarding_step: next_step_index)
    end
  end

  def all_steps_complete?
    @participant_event.onboarding_step >= steps.length - 1
  end

  def show_welcome?
    @participant_event.onboarding_intro_seen_at.nil? &&
      @participant_event.onboarding_step.zero?
  end

  # `complete` records the code of conduct before checking for a guardian or
  # an emergency contact, so an accepted code of conduct alone doesn't mean
  # the registration went through.
  def submitted?
    return false if @participant_event.code_of_conduct_accepted_at.blank?

    if @participant_event.requires_guardian?
      @participant_event.guardian_participant_events.any?
    else
      @participant_event.emergency_contacts.any?
    end
  end

  # Submitting lands on the "you're registered" screen, which shows where
  # the registration stands.
  def redirect_after_submit
    redirect_to onboarding_done_path(event_id: current_event.id)
  end

  def completion_notice(base)
    return base unless @participant_event.unaccompanied_minor_declared?

    "#{base} Since you're travelling as an unaccompanied minor, we'll reach out to you with pickup/dropoff information within 2 weeks of the event."
  end

  # Marks the UM declaration pending on submit. The reviewer email itself only
  # goes out once the guardian has double-confirmed the airline booking
  # (see ParticipantEvent#request_um_review!) — usually from the guardian
  # portal, but here too in case the guardian confirmed before resubmission.
  def request_um_review
    return unless @participant_event.unaccompanied_minor_declared?

    @participant_event.update!(um_status: :pending) if @participant_event.um_none?
    @participant_event.request_um_review!
  end

  def trigger_adult_waiver
    consent = @participant_event.find_or_create_consent!(:waiver) do |c|
      c.status = :pending
    end

    if consent.failed?
      return unless Docuseal::WaiverTemplate.retry_failed?(consent)

      consent.update!(status: :pending, failure_reason: nil)
      DocusealJobs::CreateAdultWaiverJob.perform_later(consent.id)
    elsif !consent.signed? && consent.docuseal_participant_slug.blank?
      # perform_later: the DocuSeal round-trip must not block the review-submit
      # request. The waiver page shows a brief "preparing" state until the job
      # has stored the signing slug.
      DocusealJobs::CreateAdultWaiverJob.perform_later(consent.id)
    end
  end

  def trigger_minor_waiver
    guardian_participant_event = @participant_event.guardian_participant_events.first
    return unless guardian_participant_event

    consent = @participant_event.find_or_create_consent!(:waiver) do |c|
      c.status = :pending
      c.guardian_participant_event = guardian_participant_event
    end

    if consent.failed?
      return unless Docuseal::WaiverTemplate.retry_failed?(consent)

      consent.update!(status: :pending, failure_reason: nil)
      DocusealJobs::CreateMinorWaiverJob.perform_later(consent.id)
    elsif consent.pending?
      DocusealJobs::CreateMinorWaiverJob.perform_later(consent.id)
    end
  end

  def waiver_participant_portion_signed?
    @participant_event.consents.any? { |c| c.consent_type == "waiver" && c.participant_portion_signed? }
  end

  # Exactly the consents the documents step renders a row for — the same set,
  # in the same order, as the @documents it builds. It has to match: the page
  # reloads as soon as this answer differs from what it was rendered with, so
  # a consent the page never showed (a withdrawn optional document, say)
  # would otherwise put it in a reload loop.
  def pollable_document_consents
    consents = @participant_event.consents.reload
    document_ids = @participant_event.applicable_custom_documents.select(&:participant_signs?).map(&:id)

    [
      consents.find { |c| c.consent_type == "waiver" },
      *document_ids.map { |id| consents.find { |c| c.custom_document_id == id } }
    ].compact
  end

  def load_documents_step_data
    @documents_paused = Setting.waiver_sending_paused? || current_event.guardian_invites_locked?
    @missing_guardian = @participant_event.requires_guardian? && @participant_event.guardian_participant_events.empty?

    unless @documents_paused || @missing_guardian
      ensure_waiver_consent_exists
      ensure_custom_document_consents_exist
    end

    # Signatures normally land via webhook or the embedded form's completion
    # callback; also pull pending ones from the API so documents signed in
    # another tab show up on reload.
    @participant_event.consents.reload.each do |c|
      next unless c.consent_type == "waiver" || c.custom_document_id.present?
      c.sync_from_docuseal! if c.docuseal_envelope_id.present? && !c.participant_portion_signed?
    end

    consents = @participant_event.consents.reload
    @documents = [ { name: "Event Waiver", consent: consents.find { |c| c.consent_type == "waiver" } } ]
    @participant_event.applicable_custom_documents.select(&:participant_signs?).each do |doc|
      @documents << { name: doc.name, consent: consents.find { |c| c.custom_document_id == doc.id }, custom_document: doc }
    end

    # Optional activity waivers. Offered here, but never gating the step —
    # skipping them is the whole point.
    @optional_documents = @participant_event.relevant_optional_custom_documents

    pending = @documents.reject { |d| d[:consent]&.participant_portion_signed? }
    # Physical documents are downloaded/uploaded rather than signed embedded,
    # so they never become the "current" DocuSeal document and never count as
    # "preparing" (no submission is ever created for them).
    electronic_pending = pending.reject { |d| d[:custom_document]&.physical? }
    @physical_pending = pending.select { |d| d[:custom_document]&.physical? }
    @current_document = electronic_pending.find { |d| d[:consent]&.docuseal_participant_slug.present? && !d[:consent].failed? }
    @failed_document = electronic_pending.find { |d| d[:consent]&.failed? }
    @documents_preparing = @current_document.nil? && !@documents_paused && !@missing_guardian &&
                           electronic_pending.any? { |d| d[:consent].nil? || (!d[:consent].failed? && d[:consent].docuseal_participant_slug.blank?) }
    @all_documents_signed = pending.empty?
  end

  def save_documents_step
    load_documents_step_data
    return true if @documents_paused || @missing_guardian
    return true if @all_documents_signed

    flash.now[:alert] = "Please sign all documents before continuing."
    false
  end

  def ensure_custom_document_consents_exist
    @participant_event.applicable_custom_documents.select(&:participant_signs?).each do |doc|
      consent = @participant_event.consents.find_or_create_by!(consent_type: :custom_document, custom_document: doc)
      # Physical documents are signed on paper — no DocuSeal submission.
      next if doc.physical?

      consent.restart_with_guardian_signer!

      if consent.docuseal_envelope_id.blank? && !consent.signed? && !consent.failed?
        DocusealJobs::CreateCustomDocumentJob.perform_later(consent.id)
      end
    end
  end

  def ensure_waiver_consent_exists
    if @participant_event.requires_guardian?
      guardian_participant_event = @participant_event.guardian_participant_events.first
      return unless guardian_participant_event

      consent = @participant_event.find_or_create_consent!(:waiver) do |c|
        c.status = :pending
        c.guardian_participant_event = guardian_participant_event
      end

      if consent.docuseal_participant_slug.blank? && !consent.signed? && !consent.failed?
        DocusealJobs::CreateMinorWaiverJob.perform_later(consent.id)
      end
    else
      consent = @participant_event.find_or_create_consent!(:waiver) do |c|
        c.status = :pending
      end

      if consent.docuseal_participant_slug.blank? && !consent.signed? && !consent.failed?
        DocusealJobs::CreateAdultWaiverJob.perform_later(consent.id)
      end
    end
  end

  def send_guardian_invites
    return if @participant_event.event.guardian_invites_locked?

    @participant_event.guardian_participant_events.each do |gpe|
      next if gpe.invite_token_sent_at.present?

      GuardianMailer.invitation(guardian_participant_event: gpe).deliver_later
    end
  end

  def redirect_if_withdrawn
    return unless @participant_event&.withdrawn?

    redirect_to dashboard_path, alert: "Your registration has been withdrawn from this event."
  end

  # The wizard step that fills in each requirement a participant can be
  # missing after they've submitted.
  STEP_FOR_MISSING_REQUIREMENT = {
    "profile" => "profile",
    "travel" => "travel",
    "accommodation" => "accommodation",
    "health" => "health",
    "guardian_details" => GUARDIAN_STEP
  }.freeze

  # Once submitted, a minor's answers are what their guardian is signing
  # for, and a complete registration is what the ticket was issued on.
  def redirect_if_locked
    # Accepting the code of conduct is what submitting means.
    return if @participant_event.code_of_conduct_accepted_at.blank?
    return unless @participant_event.complete? || @participant_event.requires_guardian?

    # Something of theirs is missing (a guardian never linked, an answer
    # removed, a module the event switched on since). They get that one step
    # back and nothing else: the rest is still what they submitted.
    if (step = step_reopened_after_submission)
      return if params[:step] == step && %w[show update].include?(action_name)

      redirect_to onboarding_step_path(step: step, event_id: current_event.id),
                  alert: "One part of your registration needs another look before it can be confirmed."
      return
    end

    redirect_to dashboard_path, alert: "Your registration has been submitted and cannot be edited."
  end

  def step_reopened_after_submission
    return if @participant_event.complete?

    missing_step_after_submission || (GUARDIAN_STEP if guardian_never_contacted?)
  end

  def missing_step_after_submission
    blocking = @participant_event.registration_requirements.blocking
    return unless blocking&.kind == :data

    step = STEP_FOR_MISSING_REQUIREMENT[blocking.key]
    step if steps.include?(step)
  end

  # A guardian is on file but nothing has gone to them: no waiver was
  # prepared and no invitation sent. That is a guardian added after the
  # participant submitted whose step was never saved for real. Autosave
  # creates the guardian as the form is typed, which meets the requirement
  # before the participant presses continue, so the step has to stay open
  # past that point or the submission could never resume. Not while sending
  # is on hold, though: nothing goes out to anyone's guardian then.
  def guardian_never_contacted?
    return false unless @participant_event.requires_guardian?
    return false if current_event.guardian_invites_locked? || Setting.waiver_sending_paused?

    links = @participant_event.guardian_participant_events
    links.any? &&
      links.none? { |link| link.invite_token_sent_at.present? || link.completed? } &&
      @participant_event.consent_of_type("waiver").nil?
  end

  def store_invitation_token
    return unless params[:invite].present?

    session[:invitation_token] = params[:invite]
  end

  def prepare_invitation_entry
    # A dashboard continuation is already tied to an authenticated registration
    # and remains authoritative if an old invite token is still in the session.
    if params[:event_id].present? && Event.exists?(id: params[:event_id])
      session.delete(:invitation_token)
      return
    end

    token = params[:invite] || session[:invitation_token]
    return if token.blank?

    @invitation = Invitation.find_by(token: token)
    unless @invitation
      session.delete(:invitation_token)
      @invitation_entry_state = :invalid
      @invitation_support_email = "team@hackclub.com"
      render :invitation_entry, status: :not_found
      return
    end

    prepare_invitation_presentation
    @invitation_account_mismatch = user_signed_in? && !invitation_matches_current_user?

    if @invitation.expired?
      if user_signed_in? && !@invitation_account_mismatch && existing_invited_registration?
        @resume_existing_invitation = true
        return
      end

      @invitation_entry_state = :expired
      render :invitation_entry, status: :gone
      return
    end

    if @invitation.accepted?
      if user_signed_in? && !@invitation_account_mismatch && existing_invited_registration?
        @resume_existing_invitation = true
        return
      end

      session.delete(:invitation_token) if user_signed_in? && !@invitation_account_mismatch
      @invitation_entry_state = :used
      render :invitation_entry, status: :gone
      return
    end

    unless user_signed_in?
      @invitation_entry_state = :sign_in
      render :invitation_entry
      return
    end

    return unless @invitation_account_mismatch

    @invitation_entry_state = :email_mismatch
    render :invitation_entry
  end

  def process_invitation
    # First, check for explicit event_id parameter (used for "Continue Onboarding" links)
    if params[:event_id].present?
      event = Event.find_by(id: params[:event_id])
      if event
        session.delete(:invitation_token)
        set_current_event(event)
        return
      end
    end

    if @resume_existing_invitation
      session.delete(:invitation_token)
      set_current_event(@invitation.event)
      return
    end

    # Then, check for invitation token
    token = params[:invite] || session[:invitation_token]
    return unless token

    invitation = @invitation || Invitation.find_by(token: token)
    return unless invitation

    set_current_event(invitation.event)

    # A withheld invitation opened early stays unaccepted so the release still
    # emails it (see Invitation#withheld?). The wizard is shut until then
    # anyway (ParticipantEvent#onboarding_held?).
    invitation.accept! unless invitation.accepted? || invitation.withheld?
    session.delete(:invitation_token)
  end

  def prepare_invitation_presentation
    @invitation_event = @invitation.event
    @page_brand = @invitation_event.brand_theme
    @invitation_support_email = @invitation_event.effective_support_email
    @invitation_location = [
      @invitation_event.venue_name,
      @invitation_event.location_address,
      @invitation_event.location_city,
      @invitation_event.location_country
    ].filter_map(&:presence).uniq.join(", ")
    deadline = @invitation_event.registration_close_at
    @invitation_deadline = deadline.in_time_zone(@invitation_event.event_time_zone)
      .strftime("%B %-d, %Y at %-I:%M %p %Z") if deadline
  end

  def invitation_matches_current_user?
    current_user.email.to_s.casecmp?(@invitation.email)
  end

  def existing_invited_registration?
    current_user.participant&.participant_events&.exists?(event: @invitation.event) ||
      ParticipantEvent.unclaimed_with_email(current_user.email).exists?(event: @invitation.event)
  end

  def backfill_participant_from_oidc(participant)
    oidc_attrs = participant_attrs_from_oidc
    updates = {}

    # Only backfill fields that are blank/placeholder
    updates[:legal_first_name] = oidc_attrs[:legal_first_name] if Participant.name_placeholder?(participant.legal_first_name)
    updates[:legal_last_name] = oidc_attrs[:legal_last_name] if Participant.name_placeholder?(participant.legal_last_name)
    updates[:preferred_name] = oidc_attrs[:preferred_name] if participant.preferred_name.blank? && oidc_attrs[:preferred_name].present?
    updates[:phone] = oidc_attrs[:phone] if participant.phone.blank? && oidc_attrs[:phone].present?
    updates[:date_of_birth] = oidc_attrs[:date_of_birth] if participant.date_of_birth.blank? && oidc_attrs[:date_of_birth].present?
    updates[:address_line_1] = oidc_attrs[:address_line_1] if participant.address_line_1.blank? && oidc_attrs[:address_line_1].present?
    updates[:address_line_2] = oidc_attrs[:address_line_2] if participant.address_line_2.blank? && oidc_attrs[:address_line_2].present?
    updates[:city] = oidc_attrs[:city] if participant.city.blank? && oidc_attrs[:city].present?
    updates[:state] = oidc_attrs[:state] if participant.state.blank? && oidc_attrs[:state].present?
    updates[:postal_code] = oidc_attrs[:postal_code] if participant.postal_code.blank? && oidc_attrs[:postal_code].present?
    updates[:country_of_residence] = oidc_attrs[:country_of_residence] if participant.country_of_residence.blank? && oidc_attrs[:country_of_residence].present?

    participant.update(updates) if updates.present?
  end

  def participant_attrs_from_oidc
    claims = current_user.oidc_claims || {}
    address = current_user.hack_club_auth_addresses.first || {}

    # Prefer legal names from HCA API, fall back to given/family name
    first_name = claims["legal_first_name"].presence || claims["given_name"].presence
    last_name = claims["legal_last_name"].presence || claims["family_name"].presence

    attrs = {
      email: current_user.email,
      legal_first_name: first_name,
      legal_last_name: last_name
    }

    attrs[:preferred_name] = claims["preferred_name"] if claims["preferred_name"].present?
    attrs[:phone] = claims["phone_number"] if claims["phone_number"].present?
    attrs[:date_of_birth] = Date.parse(claims["birthdate"]) if claims["birthdate"].present?

    # Handle both HCA API format (line_1) and OIDC format (street_address),
    # which an older sign-in's address can still be in
    attrs[:address_line_1] = address["line_1"] || address["street_address"] if (address["line_1"] || address["street_address"]).present?
    attrs[:address_line_2] = address["line_2"] if address["line_2"].present?
    attrs[:city] = address["city"] || address["locality"] if (address["city"] || address["locality"]).present?
    attrs[:state] = address["state"] || address["region"] if (address["state"] || address["region"]).present?
    attrs[:postal_code] = address["postal_code"] if address["postal_code"].present?
    attrs[:country_of_residence] = address["country"] if address["country"].present?

    attrs
  rescue Date::Error
    attrs
  end

  def update_user_name_from_participant
    participant = @participant_event.participant
    display_name = [ participant.preferred_name.presence || participant.legal_first_name, participant.legal_last_name ].compact.join(" ")
    current_user.update!(name: display_name) if display_name.present?
  end

  def force_html_format
    request.format = :html
  end
end
