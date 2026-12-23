module Admin
  class ParticipantsController < BaseController
    include TravelLegDateMerging
    include ServesPrivateFiles

    helper_method :can_view_full_medical?, :can_view_safeguarding?, :hidden_table_field?

    before_action :require_event_selected
    before_action :set_participant_event, except: [ :index, :table, :new_invite, :send_invite, :revoke_invite, :send_held_invitations, :sync_slack_channel_preview, :sync_slack_channel ]
    before_action :set_participant_header_data, only: [ :show, :travel, :update_travel, :accommodation, :update_accommodation, :medical, :update_medical, :safeguarding, :update_safeguarding, :consents, :notes, :history, :slack_invite_link, :merge ]
    before_action :require_safeguarding_access, only: [ :safeguarding ]

    def index
      authorize ParticipantEvent

      @show_pending_invitations = params[:status] == "pending_invitations"
      @optional_documents = current_event.active_custom_documents.select(&:optional?)

      if @show_pending_invitations
        @pending_invitations = current_event.invitations.pending.order(created_at: :desc)

        if params[:search].present?
          search_term = "%#{ActiveRecord::Base.sanitize_sql_like(params[:search])}%"
          @pending_invitations = @pending_invitations.where("email ILIKE ?", search_term)
        end

        @participant_events = current_event.participant_events.none
      else
        # preload (not includes): the string order on participants.legal_last_name
        # would otherwise flip every association into one giant eager-load LEFT JOIN.
        @participant_events = policy_scope(current_event.participant_events)
          .preload(:participant, :event, :travel_inbound, :travel_outbound, :accommodation, :medical, :safeguarding_info, :dietary, :accessibility, :consents, :emergency_contacts, :groups, guardian_participant_events: :emergency_contacts, latest_placing_scan: :scan_context)
        # Once the event has ended the status cell asks whether each row ever checked in.
        @participant_events = @participant_events.preload(scans: :scan_context) if current_event.phase_at == :ended

        if params[:search].present?
          search_term = "%#{ActiveRecord::Base.sanitize_sql_like(params[:search])}%"
          @participant_events = @participant_events.joins(:participant).where(
            "participants.legal_first_name ILIKE :term OR " \
            "participants.legal_last_name ILIKE :term OR " \
            "participants.preferred_name ILIKE :term OR " \
            "participants.email ILIKE :term",
            term: search_term
          )
        end

        if params[:status].present?
          status_filter = case params[:status]
          when "awaiting_participant" then %w[invited in_progress]
          when "awaiting_parent"     then %w[awaiting_guardian]
          else params[:status]
          end
          @participant_events = @participant_events.where(status: status_filter)
        end
      end

      if params[:flag].present?
        case params[:flag]
        when "incomplete_onboarding"
          @participant_events = @participant_events.missing_onboarding_data(accommodation_required: current_event.accommodation_enabled?, travel_required: current_event.travel_enabled?)
        when "missing_travel"
          @participant_events = @participant_events.left_joins(:travel_inbound).where(travels: { id: nil })
        when "missing_medical"
          @participant_events = @participant_events.left_joins(:medical).where(medicals: { id: nil })
        when "high_support"
          if can_view_safeguarding?
            @participant_events = @participant_events.joins(:safeguarding_info).where(safeguarding_infos: { high_support_flag: true })
          end
        when "anaphylaxis"
          @participant_events = @participant_events.joins(:medical).where(medicals: { has_anaphylaxis_risk: true })
        when "over_age_limit"
          @participant_events = @participant_events.where(id: over_age_limit_ids(@participant_events))
        end
      end

      # "<document id>:<state>" from the optional-document dropdown, which is
      # only rendered when the event has opt-in activities to filter by.
      if params[:optional_document].present? && @participant_events.is_a?(ActiveRecord::Relation)
        doc_id, state = params[:optional_document].to_s.split(":", 2)
        @participant_events = apply_optional_document_filter(@participant_events, state, doc_id)
      end

      if current_event.groups_enabled? && params[:group_id].present?
        if @participant_events.is_a?(ActiveRecord::Relation)
          if params[:group_id] == "none"
            @participant_events = @participant_events.where.not(id: GroupMembership.select(:participant_event_id))
          else
            @participant_events = @participant_events.where(id: GroupMembership.where(group_id: params[:group_id]).select(:participant_event_id))
          end
        end
      end

      if params[:checked_in].present?
        case params[:checked_in]
        when "yes"
          checked_in_ids = Scan.for_check_in.joins(:participant_event)
            .where(participant_events: { event_id: current_event.id })
            .select(:participant_event_id).distinct
          @participant_events = @participant_events.where(id: checked_in_ids)
        when "no"
          checked_in_ids = Scan.for_check_in.joins(:participant_event)
            .where(participant_events: { event_id: current_event.id })
            .select(:participant_event_id).distinct
          @participant_events = @participant_events.where.not(id: checked_in_ids)
        end
      end

      if params[:blocked_on].present? && @participant_events.is_a?(ActiveRecord::Relation)
        @participant_events = filter_by_blocking_stage(@participant_events, params[:blocked_on])
      end

      @participant_events = @participant_events.joins(:participant).order("participants.legal_last_name ASC") if @participant_events.is_a?(ActiveRecord::Relation)
    end

    # Rows rendered per page. Each row runs a few dozen cell helpers (~2ms of
    # Ruby), so rendering a whole large event in one go is what made this page
    # slow; sorting, filtering and searching still run over the whole event.
    TABLE_PER_PAGE = 100

    def table
      authorize ParticipantEvent

      @sort_field = params[:sort] || "legal_last_name"
      # Rows in birthday order narrow down a date this viewer only sees as an age.
      @sort_field = "legal_last_name" if @sort_field == "date_of_birth" && !can_view_participant_pii?
      @sort_direction = params[:direction] == "desc" ? "desc" : "asc"
      @group_by = params[:group_by].presence || "status"
      @group_by = "status" if hidden_table_field?(@group_by)
      @search = params[:search].to_s.strip.presence

      @scan_contexts = current_event.scan_contexts.to_a
      # One column, sort key and grouping per optional document — an event can
      # run several opt-in activities, and each is its own question.
      @optional_documents = current_event.active_custom_documents.select(&:optional?)

      # Search, filter and sort in SQL over every matching row, then load the
      # render-heavy associations only for the rows actually shown. Plucking
      # ids keeps the render includes out of the filtered query (no eager-load
      # JOIN explosion), and uniq drops the duplicates a has-many sort join
      # (the group sort) produces.
      scope = policy_scope(current_event.participant_events)
      scope = apply_table_search(scope)
      scope = apply_table_filters(scope)
      scope = apply_table_sorting(scope)
      ordered_ids = scope.pluck(:id).uniq

      @total_count = ordered_ids.size
      @per_page = TABLE_PER_PAGE

      if @group_by.present? && @group_by != "none"
        paginate_grouped_table(ordered_ids)
      else
        set_table_page(@total_count)
        @participant_events = load_table_rows(ordered_ids.slice((@page - 1) * @per_page, @per_page) || [])
      end
    end

    def show
      authorize @participant_event
      @participant = @participant_event.participant
      show_pending_slack_id
      @travel_inbound = @participant_event.travel_inbound&.tap { |t| t.travel_legs.load }
      @travel_outbound = @participant_event.travel_outbound&.tap { |t| t.travel_legs.load }
      @accommodation = @participant_event.accommodation
      @stays = Rooming::ParticipantStays.for(@participant_event)
      @medical = @participant_event.medical
      @dietary = @participant_event.dietary
      @accessibility = @participant_event.accessibility
      @safeguarding_info = @participant_event.safeguarding_info
      @consents = @participant_event.consents
      @guardian_participant_events = @participant_event.guardian_participant_events.includes(:guardian)
      @scans = @participant_event.scans.includes(:user, :scan_context).recent.limit(3)
      @emergency_contacts = emergency_contacts_for_profile
      @visa_letter_application = @participant_event.visa_letter_application
    end

    def link_guardian
      authorize @participant_event, :update?

      # A guardian's contact details stay hidden from PII-restricted roles, so
      # they have no business writing them either. The form is hidden for them;
      # this stops a hand-crafted POST.
      unless can_view_participant_pii?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "Your role cannot add guardians, because it cannot see their contact details."
        return
      end

      if current_user.staffing_own_registration?(@participant_event.participant)
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "This is your own registration, so another admin has to link a guardian to it."
        return
      end

      guardian_email = params[:guardian_email].to_s.strip.downcase
      participant_email = @participant_event.participant.email.to_s.strip.downcase

      if guardian_email.present? && guardian_email == participant_email
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "Guardian email cannot be the same as the participant's email address."
        return
      end

      if @participant_event.guardians.exists?(email: guardian_email)
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "Guardian already linked to this participant."
        return
      end

      # A guardian on file at another event is never picked up or rewritten
      # from here: this registration gets a row of its own (Guardian.only_on_event).
      guardian = Guardian.only_on_event(current_event).where(email: guardian_email).order(:created_at).first ||
        Guardian.new(email: guardian_email)
      if Guardians::Update.own_guardian?(current_user, guardian)
        redirect_to admin_event_participant_path(current_event, @participant_event), alert: Guardians::Update::OWN_REGISTRATION
        return
      end

      guardian.assign_attributes(
        legal_first_name: params[:guardian_first_name],
        legal_last_name: params[:guardian_last_name],
        phone: params[:guardian_phone]
      )

      on_file = guardian.persisted?
      if guardian.save
        Guardians::Update.tell_old_address(guardian.guardian_participant_events.first) if on_file
        gpe = @participant_event.guardian_participant_events.create(
          guardian: guardian,
          relationship: params[:guardian_relationship]
        )

        if gpe.persisted?
          redirect_to admin_event_participant_path(current_event, @participant_event), notice: "Guardian linked successfully."
        else
          # Anything the link itself rejected (a duplicate, or a guardian whose
          # address collides with the participant's) is worth saying out loud.
          reason = gpe.errors.full_messages.presence&.join(", ") || "Guardian already linked to this participant."
          redirect_to admin_event_participant_path(current_event, @participant_event), alert: reason
        end
      else
        redirect_to admin_event_participant_path(current_event, @participant_event), alert: "Could not save guardian: #{guardian.errors.full_messages.join(', ')}"
      end
    end

    def edit
      authorize @participant_event, :update?
      @participant = @participant_event.participant
    end

    def update
      authorize @participant_event, :update?
      @participant = @participant_event.participant

      @participant.assign_attributes(participant_params)
      guard = ParticipantEmailGuard.for_user(current_user)
      email_refusal = guard.refusal(@participant, @participant.email)
      identity_refusals = guard.refused_identity_fields(@participant)
      if email_refusal || identity_refusals.any?
        @participant.errors.add(:email, email_refusal) if email_refusal
        identity_refusals.each { |field| @participant.errors.add(field, guard.identity_refusal(@participant)) }
        return render :edit, status: :unprocessable_entity
      end

      if @participant.save
        @record = @participant
        redirect_to admin_event_participant_path(current_event, @participant_event), notice: "Participant updated successfully."
      else
        render :edit, status: :unprocessable_entity
      end
    end

    def travel
      authorize @participant_event, :view_travel?
      @travel_inbound = @participant_event.travel_inbound&.tap { |t| t.travel_legs.load } || @participant_event.build_travel_inbound
      @travel_outbound = @participant_event.travel_outbound&.tap { |t| t.travel_legs.load } || @participant_event.build_travel_outbound
      @travel_inbound.travel_legs.build(position: 0) if @travel_inbound.plane? && @travel_inbound.travel_legs.empty?
      @travel_outbound.travel_legs.build(position: 0) if @travel_outbound.plane? && @travel_outbound.travel_legs.empty?
    end

    def update_travel
      authorize @participant_event, :update_travel?
      @travel_inbound = @participant_event.travel_inbound || @participant_event.build_travel_inbound
      @travel_outbound = @participant_event.travel_outbound || @participant_event.build_travel_outbound

      Travel.transaction do
        @travel_inbound.assign_attributes(travel_params(:inbound))
        @travel_outbound.assign_attributes(travel_params(:outbound))
        inbound_saved = @travel_inbound.valid?
        outbound_saved = @travel_outbound.valid?

        if inbound_saved && outbound_saved
          @travel_inbound.save!
          @travel_outbound.save!
          redirect_to travel_admin_event_participant_path(current_event, @participant_event), notice: "Travel information updated."
        else
          raise ActiveRecord::Rollback
        end
      end

      unless performed?
        @travel_inbound.travel_legs.build(position: 0) if @travel_inbound.plane? && @travel_inbound.travel_legs.reject(&:marked_for_destruction?).empty?
        @travel_outbound.travel_legs.build(position: 0) if @travel_outbound.plane? && @travel_outbound.travel_legs.reject(&:marked_for_destruction?).empty?
        render :travel, status: :unprocessable_entity
      end
    end

    def approve_um
      authorize @participant_event, :update_travel?
      @participant_event.approve_um!(user: current_user)
      TravelCalendar::JourneyCache.clear(current_event)
      redirect_to travel_admin_event_participant_path(current_event, @participant_event), notice: "Unaccompanied minor status approved."
    end

    def reject_um
      authorize @participant_event, :update_travel?
      @participant_event.reject_um!(user: current_user)
      TravelCalendar::JourneyCache.clear(current_event)
      redirect_to travel_admin_event_participant_path(current_event, @participant_event), notice: "Unaccompanied minor status rejected."
    end

    def um_proof
      authorize @participant_event, :view_travel?
      unless @participant_event.um_proof.attached?
        redirect_to travel_admin_event_participant_path(current_event, @participant_event), alert: "No UM proof uploaded."
        return
      end

      send_private_file(@participant_event.um_proof)
    end

    def accommodation
      authorize @participant_event, :view_accommodation?
      return redirect_to admin_event_participant_path(current_event, @participant_event), alert: "Accommodation is disabled for this event." unless current_event.accommodation_enabled?

      @accommodation = @participant_event.accommodation || @participant_event.build_accommodation
    end

    def update_accommodation
      authorize @participant_event, :update_accommodation?
      return redirect_to admin_event_participant_path(current_event, @participant_event), alert: "Accommodation is disabled for this event." unless current_event.accommodation_enabled?

      @accommodation = @participant_event.accommodation || @participant_event.build_accommodation

      if @accommodation.update(accommodation_params)
        redirect_to admin_event_participant_path(current_event, @participant_event), notice: "Accommodation updated."
      else
        render :accommodation, status: :unprocessable_entity
      end
    end

    def medical
      authorize @participant_event, :view_medical?

      @medical = @participant_event.medical || @participant_event.build_medical
      @dietary = @participant_event.dietary || @participant_event.build_dietary
      @accessibility = @participant_event.accessibility || @participant_event.build_accessibility

      render :medical_read_only unless policy(@participant_event).update_medical?
    end

    def update_medical
      authorize @participant_event, :update_medical?

      @medical = @participant_event.medical || @participant_event.build_medical
      @dietary = @participant_event.dietary || @participant_event.build_dietary
      @accessibility = @participant_event.accessibility || @participant_event.build_accessibility

      ActiveRecord::Base.transaction do
        @medical.assign_attributes(medical_params)
        @dietary.assign_attributes(dietary_params)
        @accessibility.assign_attributes(accessibility_params)

        if @medical.save && @dietary.save && @accessibility.save
          redirect_to medical_admin_event_participant_path(current_event, @participant_event), notice: "Medical information updated."
        else
          raise ActiveRecord::Rollback
        end
      end

      render :medical, status: :unprocessable_entity if response.committed? == false && !performed?
    end

    def safeguarding
      authorize @participant_event, :view_safeguarding?
      @safeguarding_info = @participant_event.safeguarding_info || @participant_event.build_safeguarding_info
      @guardians = @participant_event.guardians.includes(:guardian_participant_events)
      @emergency_contacts = EmergencyContact.left_joins(:guardian_participant_event).where(
        "emergency_contacts.participant_event_id = :pe_id OR guardian_participant_events.participant_event_id = :pe_id",
        pe_id: @participant_event.id
      )
    end

    def update_safeguarding
      authorize @participant_event, :update_safeguarding?
      @safeguarding_info = @participant_event.safeguarding_info || @participant_event.build_safeguarding_info
      @guardians = @participant_event.guardians.includes(:guardian_participant_events)
      @emergency_contacts = EmergencyContact.left_joins(:guardian_participant_event).where(
        "emergency_contacts.participant_event_id = :pe_id OR guardian_participant_events.participant_event_id = :pe_id",
        pe_id: @participant_event.id
      )

      if @safeguarding_info.update(safeguarding_params)
        redirect_to admin_event_participant_path(current_event, @participant_event), notice: "Safeguarding information updated."
      else
        render :safeguarding, status: :unprocessable_entity
      end
    end

    def consents
      authorize @participant_event, :view_consents?
      @consents = @participant_event.consents.includes(:guardian_participant_event).order(:consent_type)

      # Applicable custom documents get their own section — including ones with
      # no consent row yet (consents are created lazily when someone opens the
      # document, so a doc nobody has touched would otherwise be invisible here).
      @custom_documents = @participant_event.applicable_custom_documents
      @custom_document_consents = @consents.select { |c| c.custom_document_id.present? }.index_by(&:custom_document_id)
      # Optional documents on offer that this participant hasn't taken up.
      # Listed separately so "no waiver on file" reads as "not doing the
      # activity" rather than as a chase-up.
      @unadded_optional_documents = @participant_event.available_optional_custom_documents
    end

    # Opens one signed DocuSeal document. The URL is fetched fresh because
    # DocuSeal's links can expire, and consents signed before every document
    # was stored only have the first one on file.
    def consent_document
      authorize @participant_event, :open_consent_documents?
      consent = @participant_event.consents.find(params[:consent_id])

      document = consent.refresh_documents_from_docuseal![params[:index].to_i]
      if document
        redirect_to document["url"], allow_other_host: true
      else
        redirect_to consents_admin_event_participant_path(current_event, @participant_event),
          alert: "That document isn't available from DocuSeal."
      end
    end

    # One of the photos or scans of a document signed on paper.
    def consent_upload
      authorize @participant_event, :open_consent_documents?
      consent = @participant_event.consents.find(params[:consent_id])

      send_private_file(consent.physical_uploads.attachments.find(params[:upload_id]))
    end

    def reset_waiver
      authorize @participant_event, :reset_waiver?

      waiver_consent = @participant_event.consents.find_by(consent_type: :waiver)
      if waiver_consent
        waiver_consent.reset_for_reissue!

        reopen_guardian_portal_access
        send_waiver_reset_email(waiver_type: :waiver)

        notice = if @participant_event.requires_guardian?
          "Waiver has been reset and the guardian has been emailed. A new waiver will be generated when they visit the portal."
        else
          "Waiver has been reset and the participant has been emailed. A new waiver will be generated when they visit the portal."
        end

        redirect_to consents_admin_event_participant_path(current_event, @participant_event), notice: notice
      else
        redirect_to consents_admin_event_participant_path(current_event, @participant_event),
          alert: "No waiver found to reset."
      end
    end

    def reset_freedom_waiver
      authorize @participant_event, :reset_waiver?

      freedom_waiver_consent = @participant_event.consents.find_by(consent_type: :freedom_waiver)
      if freedom_waiver_consent
        # Also clears safeguarding_info.freedom_waiver_granted.
        freedom_waiver_consent.reset_for_reissue!

        reopen_guardian_portal_access
        send_waiver_reset_email(waiver_type: :freedom_waiver)

        notice = if @participant_event.requires_guardian?
          "Freedom waiver has been reset and the guardian has been emailed. A new waiver will be generated when they visit the portal."
        else
          "Freedom waiver has been reset and the participant has been emailed. A new waiver will be generated when they visit the portal."
        end

        redirect_to consents_admin_event_participant_path(current_event, @participant_event), notice: notice
      else
        redirect_to consents_admin_event_participant_path(current_event, @participant_event),
          alert: "No freedom waiver found to reset."
      end
    end

    def resend_waiver_completion_email
      authorize @participant_event, :reset_waiver?

      waiver_consent = @participant_event.consents.find_by(consent_type: :waiver)

      unless waiver_consent&.signed?
        redirect_to consents_admin_event_participant_path(current_event, @participant_event),
          alert: "Cannot resend: waiver is not fully signed."
        return
      end

      if @participant_event.requires_guardian?
        guardian_participant_event = @participant_event.guardian_participant_events.first
        unless guardian_participant_event
          redirect_to consents_admin_event_participant_path(current_event, @participant_event),
            alert: "Cannot resend: no guardian found."
          return
        end

        unless GuardianMailer.should_notify_waiver_completion?(guardian_participant_event: guardian_participant_event)
          redirect_to consents_admin_event_participant_path(current_event, @participant_event),
            alert: "Cannot resend: the freedom waiver is not signed yet."
          return
        end

        # The email links the signed copies, and DocuSeal's links to them can
        # have expired since the waivers were signed.
        @participant_event.consents.where(consent_type: %w[waiver freedom_waiver]).signed.each(&:refresh_documents_from_docuseal!)
        GuardianMailer.waiver_completion(guardian_participant_event: guardian_participant_event).deliver_later
        redirect_to consents_admin_event_participant_path(current_event, @participant_event),
          notice: "Waiver completion email resent to guardian."
      else
        ParticipantMailer.adult_waiver_completion(participant_event: @participant_event).deliver_later
        redirect_to consents_admin_event_participant_path(current_event, @participant_event),
          notice: "Waiver completion email resent to participant."
      end
    end

    # Re-issue an electronic custom document: void the stale DocuSeal
    # submission, put the consent back to pending, and let the normal job build
    # a fresh one so whoever must sign gets a link that works.
    def resend_custom_document
      authorize @participant_event, :reset_waiver?

      custom_document, consent = custom_document_and_consent

      if (error = custom_document_resend_error(custom_document, consent))
        redirect_to consents_admin_event_participant_path(current_event, @participant_event), alert: error
        return
      end

      reissue_custom_document(custom_document, consent)

      redirect_to consents_admin_event_participant_path(current_event, @participant_event),
        notice: custom_document_resend_notice(custom_document)
    end

    # The destructive counterpart: throw away an existing signature and issue a
    # fresh document. Separate from resend so the signature can only ever be
    # discarded on purpose.
    def reset_custom_document
      authorize @participant_event, :reset_waiver?

      custom_document, consent = custom_document_and_consent

      if (error = custom_document_reset_error(custom_document, consent))
        redirect_to consents_admin_event_participant_path(current_event, @participant_event), alert: error
        return
      end

      reissue_custom_document(custom_document, consent)

      # A signature just vanished, so the participant isn't done any more and a
      # guardian who had finished needs their portal back to sign again.
      reopen_guardian_portal_access
      @participant_event.sync_status!(cause: :document_reset)

      redirect_to consents_admin_event_participant_path(current_event, @participant_event),
        notice: "The previous signature has been discarded. #{custom_document_resend_notice(custom_document)}"
    end

    def notes
      authorize @participant_event, :view_notes?
    end

    def history
      authorize @participant_event, :show?

      pe = @participant_event
      participant = pe.participant
      gpes = pe.guardian_participant_events.to_a
      # A guardian's versions hold what they changed at every event they're part of.
      guardians, shared_guardians = pe.guardians.partition { |guardian| Guardians::Update.editable_by?(current_user, guardian, current_event) }
      guardian_ids = guardians.map(&:id)
      @guardian_history_hidden = shared_guardians.any?
      gpe_ids = gpes.map(&:id)

      keys = []
      keys << [ "ParticipantEvent", [ pe.id ] ]
      keys << [ "Participant", [ participant.id ] ]
      keys << [ "GuardianParticipantEvent", gpe_ids ] if gpe_ids.any?
      keys << [ "Guardian", guardian_ids ] if guardian_ids.any?
      keys << [ "Medical", Array(pe.medical&.id) ]
      keys << [ "Dietary", Array(pe.dietary&.id) ]
      keys << [ "Accessibility", Array(pe.accessibility&.id) ]
      # The page is open to every role that can see the participant, so each
      # record type is gated by the policy that guards its own page.
      keys << [ "SafeguardingInfo", Array(pe.safeguarding_info&.id) ] if policy(pe).view_safeguarding?
      keys << [ "Accommodation", Array(pe.accommodation&.id) ]
      keys << [ "Travel", pe.travels.pluck(:id) ]
      keys << [ "TravelLeg", TravelLeg.where(travel_id: pe.travels.pluck(:id)).pluck(:id) ]
      keys << [ "Consent", pe.consents.pluck(:id) ]
      keys << [ "RegistrationChangeRequest", policy_scope(pe.registration_change_requests).pluck(:id) ]
      keys << [ "Note", policy_scope(pe.notes).pluck(:id) ]
      if policy(pe).view_safeguarding?
        keys << [ "EmergencyContact", EmergencyContact.where(participant_event_id: pe.id).or(EmergencyContact.where(guardian_participant_event_id: gpe_ids)).pluck(:id) ]
      end
      keys << [ "RoomAssignment", pe.room_assignments.ids ]
      keys << [ "RoommatePreference", pe.roommate_preferences.pluck(:id) ]
      keys << [ "RoommateExclusion", pe.roommate_exclusions.pluck(:id) ]

      conditions = keys.reject { |_, ids| ids.blank? }
      if conditions.any?
        clauses = conditions.map { "(item_type = ? AND item_id IN (?))" }.join(" OR ")
        binds = conditions.flat_map { |type, ids| [ type, ids ] }
        @versions = PaperTrail::Version.where(clauses, *binds).order(created_at: :desc).limit(500)
      else
        @versions = PaperTrail::Version.none
      end

      whodunnit_ids = @versions.map(&:whodunnit).compact.uniq
      @users_by_id = User.where(id: whodunnit_ids).index_by(&:id)
    end

    # Live flight tracking (OAG) was removed to cut cost. These endpoints are
    # kept so any stale links/bookmarks fail gracefully instead of 404ing, but
    # they no longer call any external flight API — flight data is manual now.
    def refresh_flight_tracking
      authorize @participant_event, :update_travel?
      redirect_to travel_admin_event_participant_path(current_event, @participant_event),
        alert: "Live flight tracking is disabled. Flight details are entered manually."
    end

    def refresh_flight_leg
      authorize @participant_event, :update_travel?
      respond_to do |format|
        format.json { render json: { success: false, error: "Live flight tracking is disabled." }, status: :gone }
        format.html do
          redirect_back fallback_location: travel_admin_event_participant_path(current_event, @participant_event),
            alert: "Live flight tracking is disabled. Flight details are entered manually."
        end
      end
    end

    def send_travel_update_reminder
      authorize @participant_event, :update_travel?

      if @participant_event.participant.email_undeliverable?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "#{@participant_event.participant.email} is bouncing — correct the participant's email before sending."
        return
      end

      ParticipantMailer.travel_update_reminder(participant_event: @participant_event).deliver_later
      redirect_to admin_event_participant_path(current_event, @participant_event),
        notice: "Travel update reminder sent to #{@participant_event.participant.email}."
    end

    def resync_airtable
      authorize @participant_event, :resync_external?
      if current_event.airtable_base_id.present? && !current_event.airtable_credentials?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "Airtable isn't connected for this event. Connect it under Settings, Integrations first."
        return
      end
      if current_event.airtable_credentials? && !current_event.airtable_sync_owner_has_access?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: Admin::DashboardController::AIRTABLE_OWNER_LOST
        return
      end

      AirtableJobs::PushRecordJob.perform_later(@participant_event.id)
      redirect_to admin_event_participant_path(current_event, @participant_event), notice: "Airtable sync queued."
    end

    def withdraw
      authorize @participant_event, :withdraw?
      # Rejected stays rejected: withdrawing it would turn it into something
      # the looser withdraw? bar can reinstate, side-stepping unreject?.
      if @participant_event.rejected? || @participant_event.withdrawn?
        return redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "#{@participant_event.participant.display_name} is already #{@participant_event.status}, so there's nothing to withdraw."
      end
      @participant_event.transition_to!(:withdrawn, cause: :withdrawn)
      redirect_to admin_event_participant_path(current_event, @participant_event),
        notice: "#{@participant_event.participant.display_name} has been marked as withdrawn."
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotSaved => e
      redirect_to admin_event_participant_path(current_event, @participant_event),
        alert: "Couldn't withdraw #{@participant_event.participant.display_name} — nothing was changed: #{e.message}"
    end

    # Reinstates both withdrawn and rejected registrations. Rejection has no
    # button of its own (it's set via the API or MCP), but undoing it needs
    # one, at the stricter unreject? bar.
    def unwithdraw
      authorize @participant_event, @participant_event.rejected? ? :unreject? : :withdraw?
      unless @participant_event.withdrawn? || @participant_event.rejected?
        return redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "#{@participant_event.participant.display_name} isn't withdrawn or rejected, so there's nothing to reinstate."
      end
      # Lands wherever their requirements put them (awaiting participant,
      # awaiting parent or complete). unreject? was checked above for a
      # rejected registration.
      @participant_event.reinstate!
      redirect_to admin_event_participant_path(current_event, @participant_event),
        notice: "#{@participant_event.participant.display_name} has been reinstated."
    rescue ActiveRecord::RecordInvalid, ActiveRecord::RecordNotSaved => e
      redirect_to admin_event_participant_path(current_event, @participant_event),
        alert: "Couldn't reinstate #{@participant_event.participant.display_name} — nothing was changed: #{e.message}"
    end

    def destroy
      authorize @participant_event
      participant_name = @participant_event.participant.display_name
      ActiveRecord::Base.transaction do
        @participant_event.revoke_invitations!
        @participant_event.destroy!
      end
      redirect_to admin_event_participants_path(current_event), notice: "#{participant_name} has been removed from this event."
    end

    # Tool for merging two Participant rows that belong to the same human —
    # e.g. someone who registered twice under different email addresses, so
    # their Slack link and completed registration sit on separate rows and
    # per-participant flows (channel invites) silently skip them.
    def merge
      authorize @participant_event, :merge_duplicate?

      @query = params[:q].to_s.strip
      if @query.present?
        term = "%#{ActiveRecord::Base.sanitize_sql_like(@query)}%"
        @candidates = Participant
          .where.not(id: @participant.id)
          .where(
            "legal_first_name ILIKE :term OR legal_last_name ILIKE :term OR " \
            "preferred_name ILIKE :term OR email ILIKE :term OR " \
            "CONCAT(legal_first_name, ' ', legal_last_name) ILIKE :term",
            term: term
          )
          .includes(:user, participant_events: :event)
          .order(:legal_last_name, :legal_first_name)
          .limit(20)
      end

      if params[:duplicate_id].present?
        @duplicate = Participant.where.not(id: @participant.id).find(params[:duplicate_id])
        @merge_preview = ParticipantMergeService.new(primary: @participant, duplicate: @duplicate).preview
      end
    end

    def merge_duplicate
      authorize @participant_event, :merge_duplicate?

      participant = @participant_event.participant
      duplicate = Participant.where.not(id: participant.id).find(params[:duplicate_id])
      duplicate_label = "#{duplicate.display_name} (#{duplicate.email})"

      @record = participant # audit-log against the surviving record
      actions = ParticipantMergeService.new(primary: participant, duplicate: duplicate).merge!

      summary = actions.any? ? actions.join("; ") : "nothing to transfer, deleted the duplicate record"
      redirect_to admin_event_participant_path(current_event, @participant_event),
        notice: "Merged #{duplicate_label} into this record: #{summary}."
    rescue ActiveRecord::RecordInvalid, ParticipantMergeService::Error => e
      redirect_to merge_admin_event_participant_path(current_event, @participant_event),
        alert: "Merge failed — nothing was changed: #{e.message}"
    end

    # A staff resend is usually because the old link went somewhere it
    # shouldn't have (wrong inbox, forwarded on), so on this surface it stops
    # working now and the email carries a fresh one (Guardians::ResendInvite).
    def resend_guardian_invite
      result = Guardians::ResendInvite.call(operation_context,
        participant_event: @participant_event,
        guardian_participant_event: params[:guardian_participant_event_id])
      participant_path = admin_event_participant_path(current_event, @participant_event)

      if result.success?
        redirect_to participant_path, notice: "Guardian invite resent to #{result.value.guardian.email}."
      elsif result.code == :invites_locked
        redirect_to participant_path, alert: "Guardian invites are currently locked for this event."
      else
        redirect_to participant_path, alert: result.message
      end
    end

    # "Copy Portal Link" for a guardian who has no working link: none minted
    # yet, or one whose window has lapsed. The page used to mint it
    # while rendering; now that takes this POST, and the page comes back with
    # a live link in the button. Same guards as the button: an event
    # admin, invites not locked, and a guardian who still has a portal to do.
    def guardian_portal_link
      authorize @participant_event, :guardian_portal_link?

      if current_event.guardian_invites_locked?
        redirect_to admin_event_participant_path(current_event, @participant_event), alert: "Guardian invites are currently locked for this event."
        return
      end

      gpe = @participant_event.guardian_participant_events.find(params[:guardian_participant_event_id])

      if gpe.completed?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "#{gpe.guardian.full_name} has already completed the guardian portal, so there is no link to copy."
        return
      end

      gpe.invite_url
      @record = gpe

      redirect_to admin_event_participant_path(current_event, @participant_event),
        notice: "Portal link for #{gpe.guardian.full_name} is ready to copy."
    end

    # Re-send the participant's onboarding invitation. The mailer reuses the
    # pending Invitation when there is one, so the link they were already sent
    # keeps working; an expired one is replaced with a fresh token.
    #
    # Deliberately sends even while the event is holding onboarding
    # invitations: this is one named person, chosen by a staff member, not the
    # bulk send the hold exists to time.
    def resend_invitation
      authorize @participant_event, :update?

      participant = @participant_event.participant
      error = invitation_resend_error(participant)

      if error
        redirect_to admin_event_participant_path(current_event, @participant_event), alert: error
        return
      end

      was_held = current_event.invitations.held.for_email(participant.email).exists?

      ParticipantMailer.invitation(
        email: participant.email,
        event: current_event,
        participant: participant
      ).deliver_later

      redirect_to admin_event_participant_path(current_event, @participant_event),
        notice: "Invitation #{was_held ? 'sent' : 'resent'} to #{participant.email}."
    end

    # Escape hatch for a bounce flag that's wrong, or stale because the address
    # was reactivated in Postmark. If Postmark still suppresses it, the next
    # send is refused and MailDeliveryJob flags it again, so a mistaken clear
    # costs one dropped email.
    def clear_email_bounce
      authorize @participant_event, :clear_email_bounce?
      clear_bounce_flag(@participant_event.participant)
    end

    def clear_guardian_email_bounce
      authorize @participant_event, :clear_email_bounce?
      gpe = @participant_event.guardian_participant_events.find(params[:guardian_participant_event_id])
      clear_bounce_flag(gpe.guardian)
    end

    def update_groups
      authorize @participant_event, :update?
      raise ActionController::RoutingError, "Not Found" unless current_event.groups_enabled?

      group_ids = Array(params[:group_ids]).reject(&:blank?)
      valid_ids = current_event.groups.where(id: group_ids).pluck(:id)

      ActiveRecord::Base.transaction do
        existing = @participant_event.group_memberships.pluck(:group_id)
        to_add = valid_ids - existing
        to_remove = existing - valid_ids

        @participant_event.group_memberships.where(group_id: to_remove).destroy_all
        to_add.each { |gid| @participant_event.group_memberships.create!(group_id: gid) }
      end

      redirect_to admin_event_participant_path(current_event, @participant_event),
        notice: "Groups updated."
    end

    def new_invite
      authorize current_event, :invite_participants?

      @invite = Struct.new(:email, :name, :group_ids).new("", "", [])
    end

    def send_invite
      authorize current_event, :invite_participants?

      email = params[:invite][:email]&.strip&.downcase
      name = params[:invite][:name]
      group_ids = Array(params[:invite][:group_ids]).reject(&:blank?)

      if email.blank?
        redirect_to new_invite_admin_event_participants_path(current_event), alert: "Email is required."
        return
      end

      if Ban.banned?(email)
        redirect_to new_invite_admin_event_participants_path(current_event), alert: "#{email} is banned from events and cannot be invited."
        return
      end

      # Someone who has already started registering needs no invitation: the
      # new one would only email them a link to a wizard they're already in,
      # and sit on the pending tab making them look unregistered. `invited`
      # rows stay allowed — that's the per-row Resend.
      if current_event.participant_events.where(status: ParticipantEvent::STARTED_STATUSES)
                      .joins(:participant).where("LOWER(participants.email) = ?", email).exists?
        redirect_to new_invite_admin_event_participants_path(current_event), alert: "#{email} is already registered for this event."
        return
      end

      begin
        if params[:invite][:send_now].present?
          # The pending-invitations tab's per-row Send/Resend. It emails even
          # while the event is holding onboarding invitations: the hold is the
          # event's default, and this is a staff member overriding it for one
          # named person.
          Invitation.issue!(event: current_event, email: email, name: name, group_ids: group_ids, send: false)
          participant = current_event.participants.find_by("LOWER(participants.email) = ?", email)
          ParticipantMailer.invitation(email: email, name: name, event: current_event, participant: participant).deliver_later
          redirect_to admin_event_participants_path(current_event, status: "pending_invitations"), notice: "Invitation sent to #{email}."
        elsif current_event.onboarding_invites_held?
          Invitation.issue!(event: current_event, email: email, name: name, group_ids: group_ids)
          redirect_to admin_event_participants_path(current_event, status: "pending_invitations"),
            notice: "#{email} added. Their invitation is held until this event's onboarding invitations are sent."
        else
          Invitation.issue!(event: current_event, email: email, name: name, group_ids: group_ids)
          redirect_to admin_event_participants_path(current_event), notice: "Invitation sent to #{email}."
        end
      rescue ActiveRecord::RecordInvalid => e
        redirect_to new_invite_admin_event_participants_path(current_event), alert: e.record.errors.full_messages.join(", ")
      rescue ArgumentError => e
        redirect_to new_invite_admin_event_participants_path(current_event), alert: e.message
      end
    end

    # Emails every invitation this event recorded while holding onboarding
    # invitations, and stops holding new ones. The series page has the same
    # button for every event at once.
    def send_held_invitations
      authorize current_event, :invite_participants?

      count = current_event.held_invitations_count
      current_event.release_onboarding_invites!
      @record = current_event

      redirect_to admin_event_participants_path(current_event, status: "pending_invitations"),
        notice: "Sending #{helpers.pluralize(count, 'held invitation')}. New participants will be emailed as they're added."
    end

    def revoke_invite
      authorize current_event, :invite_participants?

      invitation = current_event.invitations.find(params[:id])
      email = invitation.email
      invitation.destroy!
      redirect_to admin_event_participants_path(current_event, status: "pending_invitations"),
        notice: "Invitation for #{email} has been revoked."
    end

    def slack_invite_link
      authorize @participant_event, :update?

      unless @participant_event.complete?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "Participant must complete onboarding before linking Slack."
        return
      end

      @invite_url = slack_connect_url(@participant_event.signed_id(purpose: :slack_connect))
    end

    def invite_to_slack_channel
      authorize @participant_event, :update?

      participant = @participant_event.participant

      unless @participant_event.complete?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "Participant must complete onboarding before joining the Slack channel."
        return
      end

      participant.user&.sync_slack_id_to_participant if params[:prefill]

      unless participant.slack_user_id.present?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "Participant must link their Slack account first."
        return
      end

      unless current_event.slack_channel_for_invites.present?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "No Slack channel configured for this event."
        return
      end

      # The sync leaves out anyone banned, so adding one is always this: a
      # decision about one person, by someone who runs the event's Slack.
      # Anyone else is sent to them without being told about the ban.
      can_decide = policy(current_event).sync_slack_channel?
      if @participant_event.participant_banned? && !(params[:include_banned] && can_decide)
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: can_decide ? "#{participant.display_name} is banned from events, so they weren't added to the Slack channel." :
            "#{participant.display_name} wasn't added to the Slack channel. Ask an event admin to add them."
        return
      end

      begin
        slack_service = SlackService.new
        result = slack_service.invite_to_channel(
          channel_id: current_event.slack_channel_for_invites,
          user_id: participant.slack_user_id
        )

        if result[:already_member]
          redirect_to admin_event_participant_path(current_event, @participant_event),
            notice: "#{@participant_event.participant.display_name} is already in the Slack channel."
        else
          redirect_to admin_event_participant_path(current_event, @participant_event),
            notice: "#{@participant_event.participant.display_name} has been added to the Slack channel."
        end
      rescue SlackService::Error => e
        error_message = if e.message.include?("channel_not_found")
          "We couldn't find that Slack channel. Either it doesn't exist, or you haven't invited the Hack Club Attend bot to it yet — you can do this through Slack's channel settings."
        else
          "Failed to invite to Slack channel: #{e.message}"
        end

        redirect_to admin_event_participant_path(current_event, @participant_event), alert: error_message
      end
    end

    def sync_slack_channel_preview
      authorize current_event, :sync_slack_channel?

      unless current_event.slack_channel_for_invites.present?
        render json: { error: "No Slack channel configured for this event." }, status: :unprocessable_entity
        return
      end

      completed_participants = current_event.participant_events.complete
      with_slack = completed_participants.joins(:participant).where.not(participants: { slack_user_id: [ nil, "" ] })
      without_slack = completed_participants.joins(:participant).where(participants: { slack_user_id: [ nil, "" ] })

      last_sync = current_event.last_slack_sync_at
      last_sync_text = if last_sync.nil?
        "never"
      else
        helpers.time_ago_in_words(last_sync) + " ago"
      end

      render json: {
        slack_invite_count: with_slack.count,
        email_count: without_slack.count,
        last_sync: last_sync_text
      }
    end

    def sync_slack_channel
      authorize current_event, :sync_slack_channel?

      unless current_event.slack_channel_for_invites.present?
        redirect_to admin_event_participants_path(current_event),
          alert: "No Slack channel configured for this event."
        return
      end

      # One Slack API call per participant — far too slow to run in-request
      # for large events. The job broadcasts progress on SlackSyncChannel.
      SyncSlackChannelJob.perform_later(current_event.id, send_emails: params[:send_emails] == "1")

      @record = current_event # audit-log who kicked off the sync

      redirect_to admin_event_participants_path(current_event),
        notice: "Slack sync started — progress will appear on this page."
    end

    private

    # The participant's Slack id can trail their account's (they signed in
    # before the two were linked). Viewing the page used to save it; now the
    # page shows the id it is about to have and a job does the saving. Both
    # are about this participant row, whichever row the account's own
    # association happens to name.
    def show_pending_slack_id
      slack_id = @participant.user&.pending_participant_slack_id(@participant)
      return if slack_id.blank?

      # Shown, not changed: nothing later in the request should find the
      # record dirty and save it on the page view's behalf.
      @participant.slack_user_id = slack_id
      @participant.clear_attribute_changes([ :slack_user_id ])
      SyncParticipantSlackIdJob.perform_later_once(@participant)
    end

    # `blocked_on=<stage key>` — the series dashboard's chase links. A stage's
    # count is "whose *first* uncleared onboarding step maps to this stage", so
    # nothing else selects the same people: `awaiting_participant` is shared by
    # three stages, and `flag=missing_travel` also matches someone still stuck on
    # their profile. Withdrawn and rejected participants are excluded, exactly as
    # SeriesDashboard excludes them, so the link's list and the number on it agree.
    #
    # onboarding_progress is Ruby, not SQL (CustomDocument#applies_to? and
    # Participant#minor_on? both branch there), so this evaluates it over the
    # already-preloaded rows and hands the ids back to SQL — keeping the result a
    # relation, so the ordering and any count downstream still work. A parallel
    # SQL reimplementation would drift; see SeriesDashboard's header comment.
    # The exception is the lead stages, `invitation` and `started`, which depend
    # only on status and ParticipantEvent.onboarding_held_in:
    # SeriesDashboard.lead_stage_scope answers those in SQL.
    def filter_by_blocking_stage(scope, stage_key)
      key = stage_key.to_s

      if key == SeriesDashboard::ARRIVAL_STAGE.key.to_s
        return scope.where(id: awaiting_check_in_ids(scope))
      end

      return scope.none unless SeriesDashboard::STAGE_INDEX.key?(key.to_sym)

      scope.where(id: blocked_at_stage_ids(scope, key.to_sym))
    end

    def blocked_at_stage_ids(scope, stage_key)
      if SeriesDashboard::STAGES[SeriesDashboard::STAGE_INDEX.fetch(stage_key)].lead?
        return SeriesDashboard.lead_stage_scope(scope, current_event, stage_key).select(:id)
      end

      # An invited registration sits at a lead stage whatever its steps say,
      # and which lead stage doesn't matter here.
      active_participant_events(scope).filter_map do |pe|
        next if pe.invited?

        pe.id if SeriesDashboard::STEP_TO_STAGE[pe.onboarding_progress[:blocking_step]] == stage_key
      end
    end

    # Check-in sits after onboarding, not inside it: these are people who have
    # finished everything and still haven't walked through the door.
    def awaiting_check_in_ids(scope)
      return [] unless SeriesDashboard.arrivals_expected?(current_event)

      checked_in = Scan.for_check_in.joins(:participant_event)
        .where(participant_events: { event_id: current_event.id })
        .distinct.pluck(:participant_event_id).to_set

      active_participant_events(scope).filter_map do |pe|
        next if checked_in.include?(pe.id) || pe.invited? || pe.onboarding_progress[:blocking_step]

        pe.id
      end
    end

    # Evaluated in Ruby, like the blocking stages, so the list matches
    # ParticipantEvent#too_old_for_event? to the day, leap-day birthdays
    # included.
    def over_age_limit_ids(scope)
      # Only the birthday is needed here; the roster preloads are run once,
      # on the filtered set.
      scope.unscope(:preload, :includes, :eager_load, :order)
           .select(:id, :participant_id, :event_id)
           .preload(:participant)
           .filter_map do |pe|
        pe.association(:event).target = current_event
        pe.id if pe.too_old_for_event?
      end
    end

    def active_participant_events(scope)
      scope.to_a.reject { |pe| SeriesDashboard::INACTIVE_STATUSES.include?(pe.status) }.each do |pe|
        # onboarding_progress asks the event about accommodation, freedom waivers
        # and custom documents; pointing every row at the instance we already hold
        # memoizes active_custom_documents once instead of once per participant.
        pe.association(:event).target = current_event
      end
    end

    def set_participant_event
      @participant_event = current_event.participant_events.find(params[:id])
    end

    # Emergency contacts for the profile page. Safeguarding viewers see them in
    # full (the same list the safeguarding tab shows); PII-restricted roles get
    # a first name and a phone number, because running an incident means being
    # able to call someone. Every other role sees no section at all, which is
    # what they saw before this block existed.
    def emergency_contacts_for_profile
      return nil unless !can_view_participant_pii? || policy(@participant_event).view_safeguarding?

      EmergencyContact.left_joins(:guardian_participant_event).where(
        "emergency_contacts.participant_event_id = :pe_id OR guardian_participant_events.participant_event_id = :pe_id",
        pe_id: @participant_event.id
      ).by_priority
    end

    def set_participant_header_data
      @participant = @participant_event.participant
      @safeguarding_info = @participant_event.safeguarding_info
      @notes = policy_scope(@participant_event.notes).includes(:author).order(created_at: :desc)
    end

    def participant_params
      permitted = [
        :legal_first_name, :legal_last_name, :preferred_name, :email,
        :date_of_birth, :phone, :pronouns, :tshirt_size, :headshot
      ]
      # The edit form hides these fields for PII-restricted roles; dropping them
      # here too means a hand-crafted POST can't write (or probe) a date of
      # birth or phone number the same user isn't allowed to read back. Email
      # stays: those roles can see and search on a participant's address.
      permitted -= [ :date_of_birth, :phone ] unless can_view_participant_pii?

      params.require(:participant).permit(*permitted)
    end

    def travel_params(direction)
      key = "travel_#{direction}"
      return { direction: direction } unless params[key].present?

      allowed = [
        :arrangement_status, :mode, :carrier, :flight_number, :departure_city, :departure_time,
        :arrival_city, :arrival_time, :arrival_location, :booking_reference,
        :visa_status, :visa_notes, :is_unaccompanied_minor, :notes,
        :train_departure_station, :train_arrival_station,
        :bus_departure_location, :bus_arrival_location,
        :origin_address, :expected_arrival_time, :other_details,
        { travel_legs_attributes: [ :id, :position, :flight_code, :departure_airport, :arrival_airport,
                                    :departure_time, :departure_time_zone, :arrival_time, :arrival_time_zone,
                                    :confirmation_code, :_destroy ] }
      ]
      # The pickup address is hidden from PII-restricted roles, so the form
      # never renders the field — dropping it here as well stops a submit from
      # blanking out an address the same user cannot read back.
      allowed.delete(:origin_address) unless can_view_participant_pii?

      permitted = params.require(key).permit(*allowed).merge(direction: direction)

      normalize_leg_times!(permitted)
      permitted
    end

    def accommodation_params
      params.require(:accommodation).permit(
        :check_in_date, :check_out_date, :gender_identity, :gender_identity_other, :gender_base, :is_transgender,
        :roommate_preferences, :roommate_exclusions, :accessibility_needs, :assigned_room, :notes, :rooming_exempt,
        preferred_roommate_genders: []
      )
    end

    def medical_params
      params.fetch(:medical, {}).permit(
        :allergies, :has_anaphylaxis_risk, :medical_conditions, :medications,
        :requires_refrigeration, :emergency_action_plan, :additional_notes
      )
    end

    def dietary_params
      params.fetch(:dietary, {}).permit(
        :diet_type, :cross_contamination_risk, :intolerances,
        :life_threatening_allergies, :notes
      )
    end

    def accessibility_params
      params.fetch(:accessibility, {}).permit(
        :has_adhd, :has_dyslexia, :has_autism, :neurodivergent_notes,
        :uses_wheelchair, :step_free_required, :needs_captioning,
        :needs_large_print, :needs_sign_language, :other_needs,
        :mobility_needs, :sensory_needs, :communication_needs,
        :light_sensitivity, :noise_sensitivity, :strobe_sensitivity,
        :prayer_space_required, :requires_private_space, :religious_practices,
        :distance_limitations, :unavailable_times
      )
    end

    def safeguarding_params
      params.require(:safeguarding_info).permit(
        :high_support_flag, :high_support_notes, :freedom_waiver_granted,
        :can_leave_unaccompanied, :authorized_pickup_adults, :other_instructions
      )
    end

    # Whether this viewer gets conditions, medications and emergency plans, or
    # stops at allergies and dietary needs. Memoized: the table asks per row.
    def can_view_full_medical?
      return @can_view_full_medical if defined?(@can_view_full_medical)

      @can_view_full_medical = policy(current_event).view_full_medical_records?
    end

    def require_safeguarding_access
      return if can_view_safeguarding?

      redirect_to admin_event_participant_path(current_event, @participant_event),
        alert: "Only safeguarding leads and event admins can access this information."
    end

    def can_view_safeguarding?
      return @can_view_safeguarding if defined?(@can_view_safeguarding)

      @can_view_safeguarding = policy(current_event).view_safeguarding?
    end

    SAFEGUARDING_TABLE_FIELDS = %w[high_support freedom_waiver_granted].freeze

    # Filter and group keys the table ignores for this viewer: picking people
    # out by a flag tells you the flag, whether or not its column is shown.
    def hidden_table_field?(field)
      SAFEGUARDING_TABLE_FIELDS.include?(field) && !can_view_safeguarding?
    end

    # What grouping reads: the blocking-step and onboarding groups walk most
    # of onboarding, and the other group keys read a single association each.
    TABLE_GROUPING_INCLUDES = [
      :participant, :travel_inbound, :travel_outbound, :accommodation, :medical,
      :dietary, :accessibility, :safeguarding_info, :consents, :emergency_contacts,
      :event, :groups, { guardian_participant_events: [ :guardian, :emergency_contacts ] }
    ].freeze

    # What only the rendered cells read on top of that.
    TABLE_RENDER_PRELOADS = [
      { travel_inbound: :travel_legs, travel_outbound: :travel_legs },
      { scans: [ :scan_context, :user ] },
      { room_assignments: { room: [ :rooming_context, { participant_events: :participant } ] } }
    ].freeze

    # Groups are Ruby (most group keys aren't SQL), so a grouped
    # table still loads every matching row to bucket it — but only the page it
    # renders gets the cell-only preloads. A participant in several groups
    # (group_by "group") is a row in each, so pages count rows, not people.
    def paginate_grouped_table(ordered_ids)
      groups = group_participants(load_table_rows(ordered_ids, preload_cells: false))
      @group_sizes = groups.transform_values(&:size)
      rows = groups.flat_map { |name, pes| pes.map { |pe| [ name, pe ] } }

      set_table_page(rows.size)
      page_rows = rows.slice((@page - 1) * @per_page, @per_page) || []
      @grouped_participants = page_rows.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      @participant_events = page_rows.map(&:last).uniq
      preload_table_cells(@participant_events)
    end

    def set_table_page(row_count)
      @table_row_count = row_count
      @total_pages = [ (row_count.to_f / @per_page).ceil, 1 ].max
      @page = params[:page].to_i.clamp(1, @total_pages)
    end

    # Loads the given rows in the order of `ids`.
    def load_table_rows(ids, preload_cells: true)
      return [] if ids.empty?

      by_id = ParticipantEvent.where(id: ids).preload(*TABLE_GROUPING_INCLUDES).index_by(&:id)
      rows = ids.filter_map { |id| by_id[id] }
      preload_table_cells(rows) if preload_cells
      rows
    end

    def preload_table_cells(rows)
      ActiveRecord::Associations::Preloader.new(records: rows, associations: TABLE_RENDER_PRELOADS).call
    end

    # The same name-or-email search as the list view, so its "Table view"
    # link carries the search across.
    def apply_table_search(scope)
      return scope unless @search

      term = "%#{ActiveRecord::Base.sanitize_sql_like(@search)}%"
      scope.joins(:participant).where(
        "participants.legal_first_name ILIKE :term OR " \
        "participants.legal_last_name ILIKE :term OR " \
        "participants.preferred_name ILIKE :term OR " \
        "participants.email ILIKE :term",
        term: term
      )
    end

    def apply_table_filters(scope)
      return scope unless params[:filters].present?

      filters = parse_filters(params[:filters]).reject { |filter| hidden_table_field?(filter[:field]) }
      filter_logic = params[:filter_logic] || "and"

      if filter_logic == "or"
        apply_or_filters(scope, filters)
      else
        apply_and_filters(scope, filters)
      end
    end

    def parse_filters(raw_filters)
      return [] if raw_filters.blank?

      if raw_filters.is_a?(ActionController::Parameters) || raw_filters.is_a?(Hash)
        raw_filters.to_unsafe_h.values.map do |f|
          { field: f["field"], operator: f["operator"], value: f["value"] }
        end
      else
        raw_filters.map do |f|
          { field: f["field"], operator: f["operator"], value: f["value"] }
        end
      end
    end

    def apply_and_filters(scope, filters)
      filters.each do |filter|
        next if filter[:field].blank? || filter[:value].blank?

        scope = apply_single_filter(scope, filter[:field], filter[:operator], filter[:value])
      end
      scope
    end

    def apply_or_filters(scope, filters)
      valid_filters = filters.select { |f| f[:field].present? && f[:value].present? }

      return scope if valid_filters.empty?

      # Strip render-only includes before plucking: a filter with a raw-SQL
      # where referencing an included table would force eager_load of every
      # association, including the headshot attachment join that breaks on
      # varchar record_id = uuid participants.id.
      bare_scope = scope.except(:includes, :preload, :eager_load)
      ids = valid_filters.flat_map do |filter|
        apply_single_filter(bare_scope, filter[:field], filter[:operator], filter[:value]).pluck(:id)
      end.uniq

      scope.where(id: ids)
    end

    def apply_single_filter(scope, field, operator, value)
      case field
      when "status"
        apply_status_filter(scope, operator, value)
      when "legal_first_name", "legal_last_name", "preferred_name", "email", "pronouns"
        apply_participant_text_filter(scope, field, operator, value)
      when "age"
        apply_age_filter(scope, operator, value)
      when "tshirt_size"
        apply_participant_field_filter(scope, field, operator, value)
      when "travel_mode"
        apply_travel_mode_filter(scope, operator, value)
      when "has_anaphylaxis"
        apply_boolean_filter(scope, :medical, :has_anaphylaxis_risk, operator, value)
      when "high_support"
        apply_boolean_filter(scope, :safeguarding_info, :high_support_flag, operator, value)
      when "is_minor"
        apply_minor_filter(scope, operator, value)
      when "onboarding_complete"
        apply_onboarding_filter(scope, operator, value)
      when "waiver_signed"
        apply_waiver_filter(scope, operator, value)
      when "freedom_waiver_granted"
        apply_freedom_waiver_filter(scope, operator, value)
      when "scan_context"
        apply_scan_context_filter(scope, operator, value)
      when "group"
        apply_group_filter(scope, operator, value)
      when "optional_document"
        apply_optional_document_filter(scope, operator, value)
      else
        scope
      end
    end

    # Optional documents are per-event rows, so the document is the filter's
    # value and the operator carries the state — same shape as scan_context.
    # Looking the document up through the event's own list is what stops an
    # id from another event being filtered on.
    def apply_optional_document_filter(scope, operator, value)
      doc = optional_document_by_id(value)
      return scope unless doc

      live = Consent.where(custom_document_id: doc.id, withdrawn_at: nil).select(:participant_event_id)

      case operator
      when "added"
        scope.where(id: live)
      when "not_added"
        scope.where.not(id: live)
      when "signed"
        scope.where(id: Consent.where(custom_document_id: doc.id, withdrawn_at: nil, status: "signed").select(:participant_event_id))
      when "awaiting"
        scope.where(id: Consent.where(custom_document_id: doc.id, withdrawn_at: nil).where.not(status: "signed").select(:participant_event_id))
      when "withdrawn"
        scope.where(id: Consent.where(custom_document_id: doc.id).where.not(withdrawn_at: nil).select(:participant_event_id))
      else
        scope
      end
    end

    def apply_group_filter(scope, operator, value)
      return scope unless current_event.groups_enabled?

      group_ids = Array(value).reject(&:blank?)
      member_ids = GroupMembership.where(group_id: group_ids).select(:participant_event_id)

      case operator
      when "is", "is_any"
        scope.where(id: member_ids)
      when "is_not"
        scope.where.not(id: member_ids)
      when "is_empty"
        scope.where.not(id: GroupMembership.select(:participant_event_id))
      when "is_not_empty"
        scope.where(id: GroupMembership.select(:participant_event_id))
      else
        scope
      end
    end

    DISPLAY_STATUS_TO_DB = {
      "awaiting_participant" => %w[invited in_progress],
      "awaiting_parent"     => %w[awaiting_guardian],
      "complete"            => %w[complete],
      "withdrawn"           => %w[withdrawn],
      "rejected"            => %w[rejected]
    }.freeze

    def apply_status_filter(scope, operator, value)
      db_statuses = DISPLAY_STATUS_TO_DB[value] || [ value ]
      case operator
      when "is"
        scope.where(status: db_statuses)
      when "is_not"
        scope.where.not(status: db_statuses)
      else
        scope
      end
    end

    ALLOWED_PARTICIPANT_TEXT_FIELDS = %w[legal_first_name legal_last_name preferred_name email pronouns].freeze

    def apply_participant_text_filter(scope, field, operator, value)
      return scope unless ALLOWED_PARTICIPANT_TEXT_FIELDS.include?(field)

      table = Participant.arel_table
      column = table[field.to_sym]

      case operator
      when "contains"
        scope.joins(:participant).where(column.matches("%#{ActiveRecord::Base.sanitize_sql_like(value)}%"))
      when "equals"
        scope.joins(:participant).where(column.matches(ActiveRecord::Base.sanitize_sql_like(value)))
      when "starts_with"
        scope.joins(:participant).where(column.matches("#{ActiveRecord::Base.sanitize_sql_like(value)}%"))
      when "is_empty"
        scope.joins(:participant).where(column.eq(nil).or(column.eq("")))
      when "is_not_empty"
        scope.joins(:participant).where(column.not_eq(nil).and(column.not_eq("")))
      else
        scope
      end
    end

    ALLOWED_PARTICIPANT_FILTER_FIELDS = %w[tshirt_size].freeze

    def apply_participant_field_filter(scope, field, operator, value)
      return scope unless ALLOWED_PARTICIPANT_FILTER_FIELDS.include?(field)

      table = Participant.arel_table
      column = table[field.to_sym]

      case operator
      when "is"
        scope.joins(:participant).where(column.eq(value))
      when "is_not"
        scope.joins(:participant).where(column.not_eq(value).or(column.eq(nil)))
      else
        scope
      end
    end

    def apply_age_filter(scope, operator, value)
      event_date = current_event.local_start_date || Date.current
      birth_date = event_date - value.to_i.years

      case operator
      when "equals"
        scope.joins(:participant).where("participants.date_of_birth BETWEEN ? AND ?", birth_date - 1.year + 1.day, birth_date)
      when "greater_than"
        scope.joins(:participant).where("participants.date_of_birth < ?", birth_date)
      when "less_than"
        scope.joins(:participant).where("participants.date_of_birth > ?", birth_date)
      else
        scope
      end
    end

    def apply_travel_mode_filter(scope, operator, value)
      case operator
      when "is"
        scope.joins(:travel_inbound).where(travels: { mode: value })
      when "is_not"
        scope.joins(:travel_inbound).where.not(travels: { mode: value })
      else
        scope
      end
    end

    def apply_boolean_filter(scope, relation, field, operator, value)
      bool_value = value == "true"
      case operator
      when "is"
        scope.joins(relation).where(relation.to_s.pluralize => { field => bool_value })
      when "is_not"
        scope.joins(relation).where.not(relation.to_s.pluralize => { field => bool_value })
      else
        scope
      end
    end

    def apply_minor_filter(scope, operator, value)
      event_date = current_event.local_start_date || Date.current
      adult_birth_date = event_date - 18.years
      is_minor = value == "true"

      case operator
      when "is"
        if is_minor
          scope.joins(:participant).where("participants.date_of_birth > ?", adult_birth_date)
        else
          scope.joins(:participant).where("participants.date_of_birth <= ?", adult_birth_date)
        end
      else
        scope
      end
    end

    def apply_onboarding_filter(scope, operator, value)
      complete = value == "true"
      incomplete = current_event.participant_events.missing_onboarding_data(accommodation_required: current_event.accommodation_enabled?, travel_required: current_event.travel_enabled?)

      if complete
        scope.where.not(id: incomplete.select(:id))
      else
        scope.merge(incomplete)
      end
    end

    def apply_waiver_filter(scope, operator, value)
      signed = value == "true"
      signed_waivers = Consent.where(consent_type: "waiver", status: "signed").select(:participant_event_id)
      if signed
        scope.where(id: signed_waivers)
      else
        scope.where.not(id: signed_waivers)
      end
    end

    def apply_freedom_waiver_filter(scope, operator, value)
      granted = value == "true"
      granted_infos = SafeguardingInfo.where(freedom_waiver_granted: true).select(:participant_event_id)
      if granted
        scope.where(id: granted_infos)
      else
        scope.where.not(id: granted_infos)
      end
    end

    def apply_scan_context_filter(scope, operator, value)
      scan_context = current_event.scan_contexts.find_by(id: value)
      return scope unless scan_context

      scanned_ids = Scan.for_context(scan_context)
        .select(:participant_event_id).distinct

      case operator
      when "scanned_in"
        scope.where(id: scanned_ids)
      when "not_scanned_in"
        scope.where.not(id: scanned_ids)
      else
        scope
      end
    end

    ALLOWED_PARTICIPANT_SORT_FIELDS = %w[legal_first_name legal_last_name preferred_name email date_of_birth tshirt_size pronouns].freeze

    ARRIVAL_SUBQUERY = <<~SQL.squish.freeze
      (SELECT COALESCE(
        (SELECT MAX(tl.arrival_time) FROM travel_legs tl
         JOIN travels t ON t.id = tl.travel_id
         WHERE t.participant_event_id = participant_events.id AND t.direction = 'inbound'),
        (SELECT t.arrival_time FROM travels t
         WHERE t.participant_event_id = participant_events.id AND t.direction = 'inbound')
      ))
    SQL

    DEPARTURE_SUBQUERY = <<~SQL.squish.freeze
      (SELECT COALESCE(
        (SELECT MIN(tl.departure_time) FROM travel_legs tl
         JOIN travels t ON t.id = tl.travel_id
         WHERE t.participant_event_id = participant_events.id AND t.direction = 'outbound'),
        (SELECT t.departure_time FROM travels t
         WHERE t.participant_event_id = participant_events.id AND t.direction = 'outbound')
      ))
    SQL

    OPTIONAL_DOCUMENT_KEY_PREFIX = "optional_document:".freeze

    # Sort and group need to name one document, and neither UI has a value
    # slot of its own — hence the compound key. Resolving it against the
    # event's own document list keeps another event's id out.
    def optional_document_for_key(key)
      return nil unless key.to_s.start_with?(OPTIONAL_DOCUMENT_KEY_PREFIX)

      optional_document_by_id(key.to_s.delete_prefix(OPTIONAL_DOCUMENT_KEY_PREFIX))
    end

    def optional_document_by_id(id)
      return nil if id.blank?

      current_event.active_custom_documents.find { |doc| doc.optional? && doc.id == id }
    end

    # Ranks a participant by where they stand on one optional document, in the
    # order an organiser wants to read: done, chasing, backed out, not doing
    # it. Mirrors ParticipantEvent#optional_document_state.
    OPTIONAL_DOCUMENT_RANK_SQL = <<~SQL.squish
      CASE
        WHEN EXISTS (SELECT 1 FROM consents c WHERE c.participant_event_id = participant_events.id
                     AND c.custom_document_id = :id AND c.withdrawn_at IS NULL AND c.status = 'signed') THEN 0
        WHEN EXISTS (SELECT 1 FROM consents c WHERE c.participant_event_id = participant_events.id
                     AND c.custom_document_id = :id AND c.withdrawn_at IS NULL) THEN 1
        WHEN EXISTS (SELECT 1 FROM consents c WHERE c.participant_event_id = participant_events.id
                     AND c.custom_document_id = :id) THEN 2
        ELSE 3
      END
    SQL

    def optional_document_rank_sql(doc)
      ActiveRecord::Base.sanitize_sql_array([ OPTIONAL_DOCUMENT_RANK_SQL, { id: doc.id } ])
    end

    def apply_table_sorting(scope)
      direction = @sort_direction == "desc" ? :desc : :asc
      nulls_last = direction == :desc ? "DESC NULLS LAST" : "ASC NULLS LAST"

      if (doc = optional_document_for_key(@sort_field))
        return scope.order(Arel.sql("#{optional_document_rank_sql(doc)} #{direction.to_s.upcase}"))
      end

      case @sort_field
      when *ALLOWED_PARTICIPANT_SORT_FIELDS
        table = Participant.arel_table
        scope.joins(:participant).order(table[@sort_field.to_sym].send(direction))
      when "status"
        scope.order(status: direction)
      when "created_at"
        scope.order(created_at: direction)
      when "gender_identity"
        scope.left_joins(:accommodation).order(Arel.sql("accommodations.gender_identity #{nulls_last}"))
      when "group"
        scope.left_joins(group_memberships: :group).order(Arel.sql("groups.position #{nulls_last}, groups.name #{nulls_last}"))
      when "arrival_time"
        scope.order(Arel.sql("#{ARRIVAL_SUBQUERY} #{nulls_last}"))
      when "departure_time"
        scope.order(Arel.sql("#{DEPARTURE_SUBQUERY} #{nulls_last}"))
      else
        scope.joins(:participant).order(Participant.arel_table[:legal_last_name].send(direction))
      end
    end

    def group_participants(scope)
      if (doc = optional_document_for_key(@group_by))
        return scope.group_by { |pe| helpers.optional_document_state_label(pe.optional_document_state(doc)) }
      end

      case @group_by
      when "status"
        scope.group_by(&:display_status)
      when "travel_mode"
        scope.group_by { |pe| pe.travel_inbound&.mode || "Not set" }
      when "tshirt_size"
        scope.group_by { |pe| pe.participant.tshirt_size || "Not set" }
      when "is_minor"
        event_date = current_event.local_start_date || Date.current
        scope.group_by { |pe| pe.participant.minor_on?(event_date) ? "Minor" : "Adult" }
      when "onboarding_complete"
        scope.group_by { |pe| pe.onboarding_complete? ? "Complete" : "Incomplete" }
      when "waiver_signed"
        scope.group_by { |pe| pe.waiver_signed? ? "Signed" : "Not Signed" }
      when "freedom_waiver_granted"
        scope.group_by { |pe| pe.safeguarding_info&.freedom_waiver_granted? ? "Granted" : "Not Granted" }
      when "has_anaphylaxis"
        scope.group_by { |pe| pe.medical&.has_anaphylaxis_risk ? "Yes" : "No" }
      when "high_support"
        scope.group_by { |pe| pe.safeguarding_info&.high_support? ? "Yes" : "No" }
      when "diet_type"
        scope.group_by { |pe| pe.dietary&.diet_type&.titleize || "Not set" }
      when "group"
        scope.flat_map { |pe| pe.groups.any? ? pe.groups.map { |g| [ g.name, pe ] } : [ [ "Ungrouped", pe ] ] }
             .group_by(&:first)
             .transform_values { |pairs| pairs.map(&:last) }
      else
        { "All Participants" => scope.to_a }
      end
    end

    def send_waiver_reset_email(waiver_type:)
      if @participant_event.requires_guardian?
        # Only the guardian the waiver is issued to can sign it.
        guardian_participant_event = @participant_event.consents.find_by(consent_type: waiver_type)&.signing_guardian_participant_event
        return unless guardian_participant_event

        GuardianMailer.waiver_reset(
          guardian_participant_event: guardian_participant_event,
          waiver_type: waiver_type
        ).deliver_later
      else
        ParticipantMailer.waiver_ready(participant_event: @participant_event).deliver_later
      end
    end

    def custom_document_and_consent
      custom_document = current_event.custom_documents.find_by(id: params[:custom_document_id])
      consent = custom_document && @participant_event.consents.find_by(custom_document_id: custom_document.id)

      [ custom_document, consent ]
    end

    # Void the stale DocuSeal submission, put the consent back to pending, and
    # let the normal job build a fresh one so whoever must sign gets a working
    # link. Shared by resend and reset — they differ only in what state they
    # accept beforehand and what they clean up afterwards.
    def reissue_custom_document(custom_document, consent)
      if consent
        void_docuseal_submission(consent)
        consent.update!(
          status: :pending,
          docuseal_envelope_id: nil,
          docuseal_participant_slug: nil,
          docuseal_guardian_slug: nil,
          docuseal_template_id: nil,
          participant_signed_at: nil,
          guardian_signed_at: nil,
          signed_at: nil,
          document_url: nil,
          documents: [],
          failure_reason: nil,
          pending_on: nil,
          sent_at: nil
        )
      else
        consent = @participant_event.consents.create!(
          consent_type: :custom_document,
          custom_document: custom_document
        )
      end

      DocusealJobs::CreateCustomDocumentJob.perform_later(consent.id)

      # DocuSeal emails the guardian their link, but participants sign embedded
      # in Attend and are never emailed by DocuSeal — they need Attend's nudge.
      if custom_document.participant_signs?
        ParticipantMailer.new_document_ready(participant_event: @participant_event).deliver_later
      end

      consent
    end

    # Everything that makes resending the onboarding invitation pointless or
    # harmful, in the order an admin would hit it.
    def invitation_resend_error(participant)
      return "#{participant.display_name} is withdrawn from this event — reinstate them first." if @participant_event.withdrawn?
      return "#{participant.display_name} was rejected for this event." if @participant_event.rejected?

      unless @participant_event.invitation_resendable?
        return nothing_to_invite_error(participant)
      end

      return "#{participant.email} is bouncing — correct their email address before resending." if participant.email_undeliverable?
      return "#{participant.email} is banned from events and cannot be invited." if Ban.banned?(participant.email, slack_ids: Ban.slack_ids_for(participant))

      nil
    end

    def clear_bounce_flag(record)
      unless record.email_undeliverable?
        redirect_to admin_event_participant_path(current_event, @participant_event),
          alert: "#{record.email} isn't flagged as bouncing."
        return
      end

      @record = record # audit-log against the participant or guardian
      # update_attribute skips validations: an old row failing some unrelated
      # check shouldn't stop the flag from clearing.
      record.update_attribute(:email_undeliverable_at, nil)
      redirect_to admin_event_participant_path(current_event, @participant_event),
        notice: "Cleared the bounce flag on #{record.email}. If Postmark still has it suppressed, the next email will flag it again."
    end

    # Why there's nothing to invite them to, in the words of the status badge
    # the admin is looking at.
    def nothing_to_invite_error(participant)
      if @participant_event.awaiting_guardian?
        "#{participant.display_name} has submitted their information — what's outstanding is their guardian's. Resend the guardian invite instead."
      else
        "#{participant.display_name} has already finished onboarding."
      end
    end

    # Everything that makes a resend pointless or harmful, in the order an
    # admin would hit it. A signed document is a legal record, so discarding
    # the signature is the separate, explicit reset action.
    def custom_document_resend_error(custom_document, consent)
      return "#{quoted(custom_document)} is already signed. Use Reset to discard the signature and issue a new one." if consent&.signed?

      custom_document_sendable_error(custom_document)
    end

    def custom_document_reset_error(custom_document, consent)
      return "Document not found for this event." if custom_document.nil?

      unless consent&.signed?
        return "#{quoted(custom_document)} isn't signed, so there's nothing to reset — use Resend instead."
      end

      custom_document_sendable_error(custom_document)
    end

    # Reasons a fresh DocuSeal submission can't be built at all.
    def custom_document_sendable_error(custom_document)
      return "Document not found for this event." if custom_document.nil?

      name = quoted(custom_document)

      unless custom_document.electronic?
        return "#{name} is signed on paper, so it doesn't go through DocuSeal."
      end

      unless custom_document.applies_to?(@participant_event)
        return "#{name} doesn't apply to this participant."
      end

      if custom_document.guardian_signs? && @participant_event.requires_guardian?
        return "#{name} needs a guardian, and none is on file yet." if resend_guardian.nil?
        if current_event.guardian_invites_locked?
          return "Guardian invites are still locked for this event, so #{name} can't be sent yet."
        end
      end

      nil
    end

    def quoted(custom_document)
      "\"#{custom_document.name}\""
    end

    def resend_guardian
      @participant_event.guardian_participant_events.first&.guardian
    end

    def custom_document_resend_notice(custom_document)
      name = quoted(custom_document)

      if custom_document.signed_by_guardian?
        "#{name} has been re-sent — the guardian will be emailed a new signing link."
      elsif custom_document.guardian_signs? && @participant_event.requires_guardian?
        "#{name} has been re-sent — the participant has been emailed, and their guardian is emailed their link once the participant signs."
      else
        "#{name} has been re-sent — the participant has been emailed a link to sign it."
      end
    end

    # Best effort: the point is to stop the old link working, but a DocuSeal
    # failure mustn't block re-issuing the document.
    def void_docuseal_submission(consent)
      return if consent.docuseal_envelope_id.blank?

      Docuseal::Client.for(consent).archive_submission(consent.docuseal_envelope_id)
    rescue Docuseal::Error => e
      Rails.logger.warn(
        "Couldn't archive DocuSeal submission #{consent.docuseal_envelope_id} for consent #{consent.id}: #{e.message}"
      )
    end

    def reopen_guardian_portal_access
      return unless @participant_event.requires_guardian?

      @participant_event.reopen_guardian_portal_access!
    end
  end
end
