class GuardianPortalController < ApplicationController
  include TravelLegDateMerging
  include PhysicalDocumentUploads
  include ServesPrivateFiles
  include DocusealStatusPolling

  skip_before_action :set_current_attributes

  before_action :load_guardian_context
  before_action :redirect_if_withdrawn, except: [ :withdrawn ]
  before_action :redirect_if_expired, except: [ :expired, :withdrawn ]
  before_action :hold_until_identity_verified, except: [ :expired, :withdrawn ]
  before_action :redirect_if_completed, only: [ :show, :step, :update, :update_step ]
  before_action :redirect_unless_completed, only: [ :confirmed ]
  before_action :mark_accepted_if_needed, only: [ :update, :update_step, :complete ]

  STEPS = %w[participant_info details emergency consents].freeze
  COMPLETED_NOTICE = "Thank you! Your portion is complete.".freeze

  def show
    @steps = STEPS
    @completed_steps = completed_steps
    @docs_awaiting_participant_upload = docs_awaiting_participant_upload
  end

  def update
    if save_guardian_details(guardian_params)
      redirect_to guardian_portal_path(token: @token), notice: "Your information has been updated."
    else
      flash.now[:alert] = step_error_message
      @steps = STEPS
      @completed_steps = completed_steps
      @docs_awaiting_participant_upload = docs_awaiting_participant_upload
      render :show, status: :unprocessable_entity
    end
  end

  def step
    @step = params[:step]

    unless STEPS.include?(@step)
      redirect_to guardian_portal_path(token: @token), alert: "Invalid step."
      return
    end

    @step_index = STEPS.index(@step)
    load_wizard_position
    load_step_data
  end

  def update_step
    @step = params[:step]

    unless STEPS.include?(@step)
      redirect_to guardian_portal_path(token: @token), alert: "Invalid step."
      return
    end

    @step_index = STEPS.index(@step)

    if save_step_data
      if guardian_completion.complete!
        redirect_to guardian_portal_confirmed_path(token: @token), notice: COMPLETED_NOTICE
      elsif params[:advance] && next_step
        redirect_to guardian_portal_step_path(token: @token, step: next_step), notice: "Progress saved."
      else
        redirect_to guardian_portal_path(token: @token), notice: "Progress saved."
      end
    else
      # The step partials render bare forms, so a rejected save (a guardian
      # email or phone that matches the participant's, say) would otherwise
      # bounce back looking identical to a successful one.
      flash.now[:alert] = step_error_message
      load_wizard_position
      load_step_data
      render :step, status: :unprocessable_entity
    end
  end

  def complete
    # Same path the DocuSeal webhooks and portal saves use, so the button and
    # automatic completion can't drift apart. Already-completed links are a
    # no-op (no second confirmation email).
    guardian_completion.complete!

    if @participant_event.rejected?
      redirect_to guardian_portal_path(token: @token), alert: "This registration is no longer active, so there's nothing left to submit."
      return
    end

    unless @guardian_participant_event.completed?
      redirect_to guardian_portal_path(token: @token), alert: "Please complete all required steps before submitting."
      return
    end

    redirect_to guardian_portal_confirmed_path(token: @token), notice: COMPLETED_NOTICE
  end

  def confirmed
    @completion = RegistrationCompletionPresenter.new(@participant_event, viewer: :guardian,
      guardian_participant_event: @guardian_participant_event)
    @documents_paused = waivers_paused?
  end

  def waiver
    if waivers_paused?
      @waiver_paused = true
      return
    end

    @consent = @participant_event.consents.waiver.first

    unless @consent&.docuseal_guardian_slug.present?
      render :waiver_loading
      return
    end

    return if redirected_to_named_signer?(@consent)

    if guardian_already_signed?(@consent)
      redirect_after_signing(@consent, "Thank you for signing the waiver!")
      return
    end

    @signing_url = Docuseal.signing_url(@consent.docuseal_guardian_slug, host: @consent.docuseal_host)
  end

  def waiver_complete
    redirect_after_signing(@participant_event.consents.waiver.first, "Thank you for signing the waiver!")
  end

  def freedom_waiver
    if waivers_paused?
      @waiver_paused = true
      return
    end

    @consent = @participant_event.consents.freedom_waiver.first

    unless @consent&.docuseal_guardian_slug.present?
      render :waiver_loading
      return
    end

    return if redirected_to_named_signer?(@consent)

    if guardian_already_signed?(@consent)
      redirect_after_signing(@consent, "Thank you for completing the Freedom Waiver!")
      return
    end

    @signing_url = Docuseal.signing_url(@consent.docuseal_guardian_slug, host: @consent.docuseal_host)
  end

  def freedom_waiver_complete
    redirect_after_signing(@participant_event.consents.freedom_waiver.first, "Thank you for completing the Freedom Waiver!")
  end

  def custom_document
    @custom_document = @event.custom_documents.active.find(params[:custom_document_id])

    unless @custom_document.guardian_signs? && @custom_document.applies_to?(@participant_event)
      redirect_to guardian_portal_confirmed_path(token: @token), alert: "This document doesn't need your signature."
      return
    end

    @consent = @participant_event.consents.find_or_create_by!(
      consent_type: :custom_document,
      custom_document: @custom_document
    ) do |c|
      c.guardian_participant_event = @guardian_participant_event
    end

    # Physical documents: the guardian either uploads the signed form
    # themselves (guardian-only) or reviews the participant's uploaded photo
    # and confirms it — no DocuSeal involved.
    if @custom_document.physical?
      @awaiting_participant = @custom_document.participant_signs? && !@consent.physical_uploaded?
      return
    end

    @consent.restart_with_guardian_signer!

    if @consent.failed?
      @consent.update!(status: :pending, failure_reason: nil, docuseal_envelope_id: nil,
                       docuseal_participant_slug: nil, docuseal_guardian_slug: nil)
      DocusealJobs::CreateCustomDocumentJob.perform_later(@consent.id, "guardian")
    elsif @consent.docuseal_envelope_id.blank? && !@consent.signed?
      DocusealJobs::CreateCustomDocumentJob.perform_later(@consent.id, "guardian")
    end

    return if redirected_to_named_signer?(@consent)
    return if guardian_already_signed?(@consent)

    # An adult's submission (participant-only) —
    # there is no guardian slot on it, so don't spin on the loading screen.
    if @consent.docuseal_envelope_id.present? && @consent.docuseal_guardian_slug.blank?
      redirect_to guardian_portal_confirmed_path(token: @token),
                  notice: "#{@participant.legal_first_name} is handling this document."
      return
    end

    unless @consent.docuseal_guardian_slug.present?
      render :waiver_loading
      return
    end

    @awaiting_participant = @custom_document.participant_signs? && @custom_document.guardian_signs? && !@consent.participant_signed?
    @signing_url = Docuseal.signing_url(@consent.docuseal_guardian_slug, host: @consent.docuseal_host)
  end

  def custom_document_complete
    redirect_to guardian_portal_confirmed_path(token: @token), notice: "Thank you for signing!"
  end

  # Polled by the signing pages while the guardian's part is outstanding, the
  # same safety net the participant's documents step has
  # (OnboardingController#documents_status). Answers with the consent's id
  # once the guardian's portion is signed; the page then reloads, and the
  # signing action moves them on.
  def signing_status
    consent = @participant_event.consents.find(params[:consent_id])
    sync_from_docuseal_throttled(consent) unless consent.guardian_portion_signed?

    render json: { signed_consent_ids: consent.guardian_portion_signed? ? [ consent.id.to_s ] : [] }
  end

  # The guardian reviewed the photo of the physically signed document and
  # ticked the box confirming it's accurate and complete.
  def verify_physical_document
    @custom_document = @event.custom_documents.active.find(params[:custom_document_id])
    consent = @participant_event.consents.find_by(consent_type: :custom_document, custom_document: @custom_document)

    unless @custom_document.physical? && consent&.physical_uploaded? && !consent.signed?
      redirect_to guardian_portal_custom_document_path(token: @token, custom_document_id: @custom_document.id)
      return
    end

    unless params[:confirm_accurate] == "1"
      redirect_to guardian_portal_custom_document_path(token: @token, custom_document_id: @custom_document.id),
                  alert: "Please tick the box to confirm the document is accurate and complete."
      return
    end

    unless consent.verify_physical_upload!(@guardian_participant_event, reviewed_upload_ids: params[:reviewed_upload_ids])
      redirect_to guardian_portal_custom_document_path(token: @token, custom_document_id: @custom_document.id),
                  alert: "The upload changed after you opened this page. Please review it again, then confirm."
      return
    end

    guardian_completion.complete!
    redirect_to after_guardian_document_path, notice: "Thank you for confirming #{@custom_document.name}!"
  end

  # Guardian-only physical documents: the guardian downloads, signs on paper,
  # and uploads the photo themselves — the upload completes the consent.
  def upload_physical_document
    @custom_document = @event.custom_documents.active.find(params[:custom_document_id])

    unless @custom_document.physical? && @custom_document.signed_by_guardian? && @custom_document.applies_to?(@participant_event)
      redirect_to guardian_portal_confirmed_path(token: @token), alert: "This document doesn't need your signature."
      return
    end

    consent = @participant_event.consents.find_or_create_by!(
      consent_type: :custom_document,
      custom_document: @custom_document
    ) do |c|
      c.guardian_participant_event = @guardian_participant_event
    end

    if consent.signed?
      redirect_to guardian_portal_custom_document_path(token: @token, custom_document_id: @custom_document.id),
                  notice: "This document is already confirmed."
      return
    end

    error = attach_physical_uploads(consent, params.dig(:consent, :physical_uploads)) do
      consent.mark_physical_uploaded_by_guardian!(@guardian_participant_event)
    end
    if error
      redirect_to guardian_portal_custom_document_path(token: @token, custom_document_id: @custom_document.id), alert: error
      return
    end

    guardian_completion.complete!
    redirect_to after_guardian_document_path, notice: "\"#{@custom_document.name}\" uploaded — thank you!"
  end

  # A photo of the signed document, for the guardian to check.
  def physical_upload
    custom_document = @event.custom_documents.active.find(params[:custom_document_id])
    consent = @participant_event.consents.find_by!(consent_type: :custom_document, custom_document: custom_document)

    send_private_file(consent.physical_uploads.attachments.find(params[:upload_id]))
  end

  # Guardians can swap out their own uploads (blurry photo, wrong page) any
  # time before the document is confirmed.
  def remove_physical_upload
    @custom_document = @event.custom_documents.active.find(params[:custom_document_id])

    unless @custom_document.physical? && @custom_document.signed_by_guardian? && @custom_document.applies_to?(@participant_event)
      redirect_to guardian_portal_confirmed_path(token: @token), alert: "This document doesn't need your signature."
      return
    end

    consent = @participant_event.consents.find_by(consent_type: :custom_document, custom_document: @custom_document)
    if consent.nil? || !remove_physical_upload_attachment(consent, params[:upload_id])
      redirect_to guardian_portal_custom_document_path(token: @token, custom_document_id: @custom_document.id),
                  alert: "This upload can no longer be removed."
      return
    end

    redirect_to guardian_portal_custom_document_path(token: @token, custom_document_id: @custom_document.id),
                notice: "Upload removed."
  end

  def expired
  end

  def withdrawn
  end

  private

  # Finishes the guardian's part as soon as nothing is left for them to do, so
  # guardians who sign everything but never press "Submit and finish" don't
  # leave the participant "Awaiting Parent". complete! returns true when this
  # request completed the link.
  def guardian_completion
    @guardian_completion ||= GuardianPortalCompletion.new(@guardian_participant_event)
  end

  delegate :waivers_paused?, :participant_info_complete?, :details_complete?, :consents_complete?,
    :ensure_waiver_exists_and_triggered, to: :guardian_completion, private: true

  # Each DocuSeal form carries the name of the one guardian it was issued to,
  # and only they get its signing link: anyone else would be signing as them.
  # Returns that guardian when it isn't the one using this portal.
  def other_signing_guardian(consent)
    signer = consent&.signing_guardian_participant_event
    signer.guardian if signer && signer != @guardian_participant_event
  end
  helper_method :other_signing_guardian

  def redirected_to_named_signer?(consent)
    signer = other_signing_guardian(consent)
    return false unless signer

    redirect_to after_guardian_document_path,
                notice: "This form was issued to #{signer.legal_first_name}, so only they can sign it."
    true
  end

  # Signed in the new-tab fallback, or the embed's "completed" event never
  # reached us: opening the signing page again would only show DocuSeal's
  # "Document has been signed!" screen, with nothing to press. Pull the
  # signature from the API (the webhook may not have landed) so the page can
  # move them on instead.
  def guardian_already_signed?(consent)
    consent.sync_from_docuseal! unless consent.guardian_portion_signed?
    consent.guardian_portion_signed?
  end

  # DocuSeal sends guardians back here after they sign. Signing was often the
  # last thing left, so finish their part before sending them on. The webhook
  # usually lands after this redirect, so pull the signature from the API
  # first (as OnboardingController#waiver_complete does).
  def redirect_after_signing(consent, thanks)
    consent.sync_from_docuseal! if consent && !consent.signed?
    notice = guardian_completion.complete! ? "#{thanks} Your portion is complete." : thanks
    redirect_to after_guardian_document_path, notice: notice
  end

  # After signing or acting on a physical document, guardians mid-portal go
  # back to the consents step; guardians who already completed go to the
  # confirmed page.
  def after_guardian_document_path
    if @guardian_participant_event.completed?
      guardian_portal_confirmed_path(token: @token)
    else
      guardian_portal_step_path(token: @token, step: "consents")
    end
  end

  def load_guardian_context
    @token = params[:token]

    unless @token.present?
      render :error, status: :not_found and return
    end

    begin
      @guardian_participant_event = GuardianParticipantEvent.find_by_invite_token!(@token)
    rescue ActiveRecord::RecordNotFound
      page = GuardianParticipantEvent.find_by_expired_token(@token) ? :expired : :error
      render page, status: :not_found and return
    end

    # Keeps the invite alive while the guardian is actually working through the
    # portal, so a long gathering-documents stretch does not expire mid-flow.
    @guardian_participant_event.touch_invite_use!

    @guardian = @guardian_participant_event.guardian
    @participant_event = @guardian_participant_event.participant_event
    @participant = @participant_event.participant
    @event = @participant_event.event
    @completion = RegistrationCompletionPresenter.new(@participant_event, viewer: :guardian,
      guardian_participant_event: @guardian_participant_event)
  end

  def mark_accepted_if_needed
    return if @guardian_participant_event.accepted_at.present?

    @guardian_participant_event.mark_accepted!
  end

  def redirect_if_withdrawn
    return unless @participant_event.withdrawn?

    redirect_to guardian_portal_withdrawn_path(token: @token)
  end

  def redirect_if_expired
    return unless @guardian_participant_event.invite_expired?

    redirect_to guardian_portal_expired_path(token: @token)
  end

  # The guardian's part comes after the participant has verified their identity.
  # A link can still get here first: staff can copy one, and the portal center
  # opens a portal for any guardian on file. Someone who finished before the
  # event required this keeps what they did.
  def hold_until_identity_verified
    return if @guardian_participant_event.completed?
    return unless @participant_event.guardian_waiting_for_identity_verification?

    render :identity_pending, formats: :html, status: :forbidden
  end

  def redirect_if_completed
    return unless @guardian_participant_event.completed?

    redirect_to guardian_portal_confirmed_path(token: @token)
  end

  # The confirmed page tells guardians their information "is submitted", so a
  # guardian who hasn't finished goes to the overview, which shows what's left
  # (and the "Submit and finish" button). Keep any flash from the redirect
  # that brought them here.
  def redirect_unless_completed
    return if @guardian_participant_event.completed?

    flash.keep
    redirect_to guardian_portal_path(token: @token)
  end

  def step_params(step_name)
    case step_name
    when "participant_info"
      {
        participant: params.fetch(:participant, {}).permit(
          :legal_first_name, :legal_last_name, :date_of_birth,
          :phone, :pronouns, :address_line_1, :address_line_2,
          :city, :state, :postal_code, :country_of_residence, :tshirt_size
        ),
        medical: params.fetch(:medical, {}).permit(
          :allergies, :medical_conditions, :medications, :allergy_severity, :emergency_action_plan, :additional_notes,
          :has_anaphylaxis_risk, :requires_refrigeration, :section_response, :clear_details
        ),
        dietary: params.fetch(:dietary, {}).permit(
          :diet_type, :intolerances, :life_threatening_allergies, :notes, :cross_contamination_risk,
          :section_response, :clear_details
        ),
        accessibility: params.fetch(:accessibility, {}).permit(
          :has_adhd, :has_dyslexia, :has_autism, :neurodivergent_notes,
          :uses_wheelchair, :step_free_required, :needs_large_print,
          :needs_captioning, :needs_sign_language, :other_needs, :mobility_needs,
          :sensory_needs, :communication_needs, :religious_practices,
          :distance_limitations, :unavailable_times, :light_sensitivity,
          :noise_sensitivity, :prayer_space_required, :requires_private_space,
          :strobe_sensitivity, :section_response, :clear_details
        ),
        travel_inbound: params.fetch(:travel_inbound, {}).permit(
          :mode, :is_unaccompanied_minor,
          :train_departure_station, :train_arrival_station,
          :bus_departure_location, :bus_arrival_location,
          :origin_address, :expected_arrival_time, :other_details,
          :departure_time, :arrival_time,
          travel_legs_attributes: [ :id, :position, :flight_code, :departure_airport, :arrival_airport,
                                   :departure_time, :departure_time_zone, :arrival_time, :arrival_time_zone, :confirmation_code, :_destroy ]
        ),
        travel_outbound: params.fetch(:travel_outbound, {}).permit(
          :mode, :is_unaccompanied_minor,
          :train_departure_station, :train_arrival_station,
          :bus_departure_location, :bus_arrival_location,
          :origin_address, :expected_arrival_time, :other_details,
          :departure_time, :arrival_time,
          travel_legs_attributes: [ :id, :position, :flight_code, :departure_airport, :arrival_airport,
                                   :departure_time, :departure_time_zone, :arrival_time, :arrival_time_zone, :confirmation_code, :_destroy ]
        )
      }
    when "details"
      params.require(:guardian).permit(
        :legal_first_name, :legal_last_name, :email, :phone,
        :address_line_1, :address_line_2, :city, :state, :postal_code, :country
      )
    when "emergency"
      params.require(:guardian_participant_event).permit(
        :emergency_medical_consent,
        :otc_medication_consent,
        emergency_contacts_attributes: [
          :id,
          :name,
          :relationship,
          :phone,
          :email,
          :priority,
          :_destroy
        ]
      )
    when "consents"
      params.require(:consent).permit(:consent_type, :agreed, :signature)
    else
      {}
    end
  end

  def guardian_params
    params.require(:guardian).permit(
      :legal_first_name, :legal_last_name, :email, :phone,
      :address_line_1, :address_line_2,
      :city, :state, :postal_code, :country
    )
  end

  def completed_steps
    completed = []
    completed << "participant_info" if participant_info_complete?
    completed << "details" if details_complete?
    completed << "emergency" if @guardian_participant_event.emergency_contacts.any?
    completed << "consents" if consents_complete?
    completed
  end

  # Dual-signer physical documents the participant hasn't uploaded yet. These
  # don't block the guardian's submission (see GuardianPortalCompletion#pending_consent_types), but the
  # guardian will be asked to confirm them later — the overview must say so
  # instead of claiming everything is done.
  def docs_awaiting_participant_upload
    @participant_event.applicable_custom_documents.select do |doc|
      next false unless doc.physical? && doc.participant_signs? && doc.guardian_signs?

      consent = @participant_event.consents.find_by(consent_type: "custom_document", custom_document: doc)
      !consent&.signed? && !consent&.physical_uploaded?
    end
  end

  # Data the wizard's position indicator needs on every step render.
  def load_wizard_position
    @steps = STEPS
    @current_step = @step
    @completed_steps = completed_steps
  end

  def load_step_data
    case @step
    when "participant_info"
      @participant_data = @participant
      @medical = @participant_event.medical || @participant_event.build_medical
      @dietary = @participant_event.dietary || @participant_event.build_dietary
      @accessibility = @participant_event.accessibility || @participant_event.build_accessibility
      @travel_inbound = @participant_event.travel_inbound || @participant_event.travels.build(direction: "inbound")
      @travel_inbound.travel_legs.build(position: 0) if @travel_inbound.travel_legs.empty?
      @travel_outbound = @participant_event.travel_outbound || @participant_event.travels.build(direction: "outbound")
      @travel_outbound.travel_legs.build(position: 0) if @travel_outbound.travel_legs.empty?
    when "details"
      @guardian_data = @guardian
    when "emergency"
      ensure_guardian_emergency_contact_exists
      @emergency_contacts = @guardian_participant_event.emergency_contacts.by_priority.reload
      @emergency_contact ||= if params[:contact_id].present?
        @guardian_participant_event.emergency_contacts.find_by(id: params[:contact_id])
      end
      @emergency_contact ||= @guardian_participant_event.emergency_contacts.build(priority: next_priority(@emergency_contacts))
    when "consents"
      @waivers_paused = waivers_paused?
      ensure_waiver_exists_and_triggered
      consent_types = Consent::REQUIRED_CONSENT_TYPES.dup
      consent_types -= [ "freedom_waiver" ] unless @event.freedom_waivers_enabled?
      @consents = @participant_event.consents.where(consent_type: consent_types)
      @required_consent_types = consent_types
    end
  end

  def step_error_message
    messages = [ @guardian, @participant ].compact.flat_map { |record| record.errors.full_messages }
    return "We couldn't save your changes. Please check the highlighted fields and try again." if messages.empty?

    messages.uniq.to_sentence
  end

  def save_step_data
    case @step
    when "participant_info"
      save_participant_info_data
    when "details"
      guardian_saved = save_guardian_details(step_params("details"))
      relationship_saved = params[:relationship].present? ? @guardian_participant_event.update(relationship: params[:relationship]) : true
      guardian_saved && relationship_saved
    when "emergency"
      save_emergency_contact_data
    when "consents"
      consent_params = step_params("consents")
      consent = @guardian_participant_event.consents.find_or_initialize_by(consent_type: consent_params[:consent_type])
      consent.update(consent_params)
    else
      true
    end
  end

  # This link proves one registration's guardian, while the email and phone on
  # the guardian row open every registration it is linked to in the portal
  # center. So once the row is shared they can't be changed from here; and when
  # they do change, the address on file until now is told.
  def save_guardian_details(details)
    if details[:phone].present? && @participant.phone.present? &&
        PhoneNormalizer.normalize(details[:phone]) == @participant.phone
      @guardian.errors.add(:phone, "cannot be the same as the participant's phone number")
      return false
    end

    email_was = @guardian.email
    @guardian.assign_attributes(details)
    return false unless @guardian.valid?

    # A row with no phone yet has none to take over, so one can be added.
    changed = []
    changed << :email if @guardian.will_save_change_to_email?
    changed << :phone if @guardian.will_save_change_to_phone? && @guardian.phone_in_database.present?

    if changed.any? && @guardian_participant_event.guardian_shared?
      changed.each { |field| @guardian.errors.add(field, "is shared with another registration and can't be changed here. Please contact #{@event.effective_support_email}.") }
      return false
    end

    return false unless @guardian.save

    # The guardian vouches for the number by saving it here (see
    # GuardianParticipantEvent.opened_by_phone).
    @guardian_participant_event.update!(phone_confirmed_at: Time.current) if details[:phone].present?

    if changed.any?
      GuardianMailer.contact_details_changed(guardian_participant_event: @guardian_participant_event,
        email: email_was, changed: changed.map(&:to_s)).deliver_later
    end
    true
  end

  def locked_identity_fields
    @locked_identity_fields ||=
      if @participant_event.participant.identity_relied_on_outside?(@participant_event)
        @participant_event.participant.identity_fields_on_file
      elsif @participant_event.too_old_for_event?
        [ :date_of_birth ]
      else
        []
      end
  end
  helper_method :locked_identity_fields

  def save_participant_info_data
    all_params = step_params("participant_info")

    medical = @participant_event.medical || @participant_event.build_medical
    dietary = @participant_event.dietary || @participant_event.build_dietary
    accessibility = @participant_event.accessibility || @participant_event.build_accessibility
    health_records = [
      [ medical, guardian_health_record_params(medical, all_params[:medical]), "Medical information" ],
      [ dietary, guardian_health_record_params(dietary, all_params[:dietary]), "Dietary information" ],
      [ accessibility, guardian_health_record_params(accessibility, all_params[:accessibility]), "Accessibility information" ]
    ]
    health_records.each { |record, attributes, _label| record.assign_attributes(attributes) }
    health_valid = health_records.all? { |record, _attributes, _label| record.valid? }
    unless health_valid
      health_records.each do |record, _attributes, label|
        record.errors.full_messages.each { |error| @participant.errors.add(:base, "#{label}: #{error}") }
      end
      return false
    end
    ActiveRecord::Base.transaction { health_records.each { |record, _attributes, _label| record.save! } }

    # A birthday that ages the participant out is locked for guardians too;
    # it only moves through a staff-reviewed change request (see
    # OnboardingController#assign_profile_attributes). So are the name and
    # birthday another event's registration was submitted with: this guardian's
    # link is only for this one.
    locked = locked_identity_fields
    @participant.assign_attributes(all_params[:participant])
    @participant.restore_attributes(locked)
    participant_saved = @participant.save
    medical_saved = dietary_saved = accessibility_saved = true

    # Save travel data
    inbound_saved = outbound_saved = true
    if @event.travel_enabled?
      inbound_params = all_params[:travel_inbound] || {}
      outbound_params = all_params[:travel_outbound] || {}

      # Skip saving empty legs when not plane mode
      inbound_params.delete(:travel_legs_attributes) if inbound_params[:mode] != "plane"
      outbound_params.delete(:travel_legs_attributes) if outbound_params[:mode] != "plane"

      # UM is the airline's paid chaperone service, not just "under 18 flying
      # alone" — the adult must explicitly confirm the booking is real.
      um_declared = um_declared_in?(inbound_params) || um_declared_in?(outbound_params)
      if um_declared && params[:um_guardian_confirmation] != "1"
        flash.now[:alert] = "Please confirm that your child is formally booked with the airline's unaccompanied minor service (or untick the unaccompanied minor option if they are not)."
        return false
      end

      # Convert manual wall-clock leg times to UTC using their picked/airport timezone
      normalize_leg_times!(inbound_params)
      normalize_leg_times!(outbound_params)

      inbound = @participant_event.travel_inbound || @participant_event.travels.build(direction: "inbound")
      inbound.assign_attributes(inbound_params)
      inbound_saved = inbound.save

      outbound = @participant_event.travel_outbound || @participant_event.travels.build(direction: "outbound")
      outbound.assign_attributes(outbound_params)
      outbound_saved = outbound.save

      @participant_event.update(um_guardian_confirmed_at: um_declared ? (@participant_event.um_guardian_confirmed_at || Time.current) : nil)
      # reload: the travel has_one associations were cached before the travels
      # above were created, and request_um_review! re-derives the declaration.
      @participant_event.reload.request_um_review! if um_declared
    end

    @guardian_participant_event.update(participant_info_reviewed_at: Time.current)

    participant_saved && medical_saved && dietary_saved && accessibility_saved && inbound_saved && outbound_saved
  end

  def guardian_health_record_params(record, attributes)
    values = attributes.to_h.symbolize_keys
    clear = ActiveModel::Type::Boolean.new.cast(values.delete(:clear_details))
    # A series that hides the privacy notes offers no private follow-up, so a
    # new "private" answer is ignored; one already saved is kept.
    if values[:section_response] == "private" && @event.hide_privacy_notes? && !record.section_response_private?
      values.delete(:section_response)
    end
    if values[:section_response] == "nothing_to_add" && clear
      record.class.health_section_detail_fields.each do |field|
        values[field] = record.class.health_section_boolean_fields.include?(field) ? false : nil
      end
    end
    values[:diet_type] = nil if record.is_a?(Dietary) && values[:diet_type].blank?
    values
  end

  def um_declared_in?(travel_params)
    travel_params[:mode] == "plane" &&
      ActiveRecord::Type::Boolean.new.cast(travel_params[:is_unaccompanied_minor])
  end

  def save_emergency_contact_data
    contact_params = params.require(:emergency_contact).permit(:id, :name, :relationship, :phone, :email, :priority)

    @emergency_contact = if contact_params[:id].present?
      @guardian_participant_event.emergency_contacts.find_by(id: contact_params[:id])
    end
    @emergency_contact ||= @guardian_participant_event.emergency_contacts.build

    @emergency_contact.assign_attributes(contact_params.except(:id))
    @emergency_contact.save
  end

  def next_step
    current_index = STEPS.index(@step)
    STEPS[current_index + 1] if current_index && current_index < STEPS.length - 1
  end

  def next_priority(contacts)
    max_priority = contacts.map(&:priority).compact.max || 0
    [ max_priority + 1, 3 ].min
  end

  def ensure_guardian_emergency_contact_exists
    return if @guardian_participant_event.emergency_contacts.exists?
    return unless @guardian.phone.present?

    @guardian_participant_event.emergency_contacts.create!(
      name: @guardian.full_name,
      phone: @guardian.phone,
      email: @guardian.email,
      relationship: @guardian_participant_event.relationship.presence || "Parent/Guardian",
      priority: 1
    )
  end
end
