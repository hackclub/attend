module RegistrationForm
  # A minor's parent or guardian: who they are and how to reach them. Only
  # that. What the guardian themselves agrees to happens in the guardian
  # portal, which they reach from the invitation Attend emails them.
  class Guardian
    EMAIL_LOCKED_MESSAGE = "This guardian's email cannot be changed here after access or consent was issued. Please ask event staff to correct it.".freeze
    SHARED_MISMATCH_MESSAGE = "We couldn't save these guardian details. Please check the name, email address and phone number, or ask event staff for help.".freeze

    attr_reader :participant_event

    def initialize(participant_event)
      @participant_event = participant_event
    end

    def link = participant_event.guardian_participant_events.first

    # attrs: legal_first_name, legal_last_name, email, phone.
    #
    # The wizard's Continue button passes a half-filled form straight through
    # (it saved nothing, and the submit check catches a missing guardian);
    # `require_details: true` is for a caller that means to save one.
    def save(attrs, relationship:, require_details: false)
      guardian_attrs = attrs.to_h.symbolize_keys.slice(:legal_first_name, :legal_last_name, :email, :phone)

      if guardian_attrs[:email].blank? || guardian_attrs[:legal_first_name].blank?
        return Result.success unless require_details

        return Result.from_errors([
          ({ field: "first_name", message: "Please enter your guardian's first name." } if guardian_attrs[:legal_first_name].blank?),
          ({ field: "email", message: "Please enter your guardian's email address." } if guardian_attrs[:email].blank?)
        ].compact)
      end

      # Ensure guardian phone is not the same as the participant's phone
      if guardian_attrs[:phone].present? && participant.phone.present?
        guardian_phone_e164 = PhoneNormalizer.normalize(guardian_attrs[:phone])
        if guardian_phone_e164 && guardian_phone_e164 == participant.phone
          return Result.failure("Guardian phone number cannot be the same as the participant's phone number.", field: "phone")
        end
      end

      if email_matches_participant?(guardian_attrs[:email])
        return Result.failure("Guardian email address cannot be the same as the participant's email address.", field: "email")
      end

      existing = link
      existing ? update_linked(existing, guardian_attrs, relationship) : link_new(guardian_attrs, relationship)
    end

    # Guardian rows are shared: two siblings registering with the same parent
    # link to one row, and that row's contact details are what the portal centre
    # verifies ownership against. Typing a guardian's email proves nothing about
    # being that guardian, so a registration may only rewrite a row that is
    # linked to it alone. Anyone else's row is linked to as-is, and only
    # when the typed details agree with what is already on file.
    def shared?(guardian)
      guardian.linked_outside?(participant_event)
    end

    # A guardian can have a row for more than one event (see
    # Guardian.only_on_event), and an older one may be out of date. This event's
    # rows come first, then the oldest.
    def guardians_with_email(email)
      return [] if email.blank?

      on_this_event = GuardianParticipantEvent.joins(:participant_event)
        .where(participant_events: { event_id: participant_event.event_id }).select(:guardian_id)
      guardians = ::Guardian.where("LOWER(email) = ?", email.to_s.strip.downcase).order(:created_at)
      guardians.where(id: on_this_event) + guardians.where.not(id: on_this_event)
    end

    # phone_required: for a guardian this registration isn't linked to yet. The
    # number on file has to be typed too, or a name and an email would be enough
    # to link to someone else's guardian. Once linked, the form leaves a shared
    # guardian's number out, so a blank one only means it wasn't retyped.
    def details_match?(guardian, attrs, phone_required: false)
      return false unless guardian.email.to_s.strip.casecmp?(attrs[:email].to_s.strip)
      return false unless guardian.legal_first_name.to_s.strip.casecmp?(attrs[:legal_first_name].to_s.strip)
      return false unless guardian.legal_last_name.to_s.strip.casecmp?(attrs[:legal_last_name].to_s.strip)
      return !phone_required || guardian.phone.blank? if attrs[:phone].blank?

      PhoneNormalizer.normalize(attrs[:phone]) == PhoneNormalizer.normalize(guardian.phone)
    end

    def email_locked?(guardian, requested_email)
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

    def email_matches_participant?(email)
      return false if email.blank?

      participant_email = participant.email
      return false if participant_email.blank?

      email.strip.downcase == participant_email.strip.downcase
    end

    private

    def participant = participant_event.participant

    def update_linked(existing, guardian_attrs, relationship)
      guardian = existing.guardian

      # See #shared?: a row other registrations link to is never rewritten
      # from here, and the typed details have to match it.
      if shared?(guardian)
        return Result.failure(SHARED_MISMATCH_MESSAGE) unless details_match?(guardian, guardian_attrs)

        return existing.update(relationship: relationship) ? Result.success : invalid(existing)
      end

      return Result.failure(EMAIL_LOCKED_MESSAGE, field: "email") if email_locked?(guardian, guardian_attrs[:email])

      guardian.assign_attributes(guardian_attrs)
      return invalid(guardian) unless guardian.save

      existing.relationship = relationship
      if guardian.email_previously_changed?
        # A guardian who hasn't finished gets a fresh token, so the link
        # already sent to the old address stops working.
        existing.completed? ? existing.update!(invite_token_sent_at: nil) : existing.revoke_invite_token!
      end
      existing.save ? Result.success : invalid(existing)
    end

    def link_new(guardian_attrs, relationship)
      # Asked for before the lookup, so the answer is the same whether or not
      # the guardian is already in Attend.
      return Result.failure("Please enter your guardian's phone number.", field: "phone") if guardian_attrs[:phone].blank?

      guardians = guardians_with_email(guardian_attrs[:email])

      if guardians.any?
        guardian = guardians.find { |candidate| details_match?(candidate, guardian_attrs, phone_required: true) }
        return Result.failure(SHARED_MISMATCH_MESSAGE) unless guardian
      else
        guardian = ::Guardian.new(guardian_attrs)
        return invalid(guardian) unless guardian.save
      end

      created = participant_event.guardian_participant_events.create(guardian: guardian, relationship: relationship)
      created.persisted? ? Result.success : invalid(created)
    end

    FIELD_NAMES = { "legal_first_name" => "first_name", "legal_last_name" => "last_name" }.freeze

    # A record that wouldn't save. The wizard says nothing more for these
    # (see OnboardingController#save_guardian_data), so they carry a code it
    # can tell apart.
    def invalid(record)
      Result.from_errors(
        record.errors.map { |e| { field: FIELD_NAMES.fetch(e.attribute.to_s, e.attribute.to_s), message: e.full_message } },
        code: :record_invalid
      )
    end
  end
end
