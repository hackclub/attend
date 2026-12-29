module RegistrationForm
  # Submitting a registration: the participant accepts the code of conduct,
  # and everything that follows from that. The status moves on, the waiver is
  # prepared, and a minor's guardian is invited.
  #
  # The outcome says where the participant goes next:
  #   :done           nothing more for them to do here
  #   :sign_waiver    their waiver was prepared just now and needs signing
  # and a failure's code says what stopped it:
  #   :steps_incomplete, :accounts_missing, :identity_unverified, :code_of_conduct_required,
  #   :guardian_missing, :emergency_contact_missing, :documents_unsigned
  class Submission
    attr_reader :participant_event

    def initialize(participant_event, user:)
      @participant_event = participant_event
      @user = user
      @steps = Steps.new(participant_event)
    end

    # require_steps: the wizard's rule, that every step was walked through.
    # A caller with no steps to walk (the API) checks what is on file instead.
    def call(accepted:, signature:, require_steps: true)
      if require_steps
        return Result.failure("Please complete all steps before submitting.", code: :steps_incomplete) unless @steps.all_complete?
      elsif (problem = outstanding_before_submit)
        return problem
      end

      if (missing = @steps.missing_required_accounts).any?
        names = missing.map { |provider| AccountLinking.provider_name(provider) }.to_sentence
        return Result.failure("Please connect your #{names} account before submitting.", code: :accounts_missing, providers: missing)
      end

      identity = @steps.identity_verification_status(fresh: true)
      if identity && identity != "verified"
        return Result.failure(HackClubAuth::Verification.message_for(identity), code: :identity_unverified,
          verification_status: identity, verification_url: HackClubAuth::Verification::VERIFY_URL)
      end

      unless accepted && signature.present?
        return Result.failure(
          "You must accept the Code of Conduct and Safeguarding Policy and provide your signature.",
          code: :code_of_conduct_required
        )
      end

      participant_event.update!(code_of_conduct_accepted_at: Time.current, code_of_conduct_signature: signature)

      update_user_name
      request_um_review
      finish
    end

    # What follows the code of conduct being accepted. Also where a
    # submission resumes after the lock reopened a step, so everything here
    # has to be safe to run twice.
    def finish
      # An adult has no use for guardian links left over from before their
      # date of birth was corrected. They go before the status is derived: a
      # guardian's emergency contacts count towards an adult's registration,
      # so deriving it first could complete (and confirm by email) someone who
      # is about to be sent back for a contact of their own.
      unless participant_event.requires_guardian?
        SyncsRegistration.suspended { participant_event.guardian_participant_events.destroy_all }
      end

      # Submitting is a requirement like any other: a minor moves on to waiting
      # for their guardian, and someone whose signatures are already in is done.
      participant_event.sync_status!(cause: :submitted)

      participant_event.requires_guardian? ? finish_minor : finish_adult
    end

    # For a caller that doesn't walk the wizard: what is on file has to cover
    # everything the wizard would have asked before its review step.
    def outstanding_before_submit
      missing = participant_event.registration_requirements.unmet
        .select { |requirement| requirement.kind == :data }
        .map(&:key) - %w[guardian_details emergency_contacts]
      if missing.any?
        return Result.failure("Some sections still need filling in: #{missing.to_sentence}.", code: :steps_incomplete, sections: missing)
      end

      if participant_event.participant.tshirt_size.blank?
        return Result.failure("Some sections still need filling in: profile.", code: :steps_incomplete, sections: [ "profile" ])
      end

      documents = Documents.new(participant_event)
      return nil if documents.blocked? || documents.all_signed?

      Result.failure("Please sign all documents before submitting.", code: :documents_unsigned)
    end

    def completion_notice(base)
      return base unless participant_event.unaccompanied_minor_declared?

      "#{base} Since you're travelling as an unaccompanied minor, we'll reach out to you with pickup/dropoff information within 2 weeks of the event."
    end

    private

    def event = participant_event.event

    def sending_on_hold?
      event.guardian_invites_locked? || Setting.waiver_sending_paused?
    end

    def finish_minor
      if participant_event.guardian_participant_events.empty?
        return Result.failure("Please add your guardian's details before submitting.", code: :guardian_missing)
      end

      # The guardian can finish everything, waiver and portal, before the
      # participant hits submit, so accepting the code of conduct just now
      # may have been the last piece.
      if participant_event.complete? || sending_on_hold?
        Result.success(outcome: :done)
      elsif waiver_participant_portion_signed?
        # Already signed during the documents step
        send_guardian_invites
        Result.success(outcome: :done)
      else
        trigger_minor_waiver
        send_guardian_invites
        Result.success(outcome: :sign_waiver,
          notice: completion_notice("Almost done! Please sign your waiver, then we'll send it to your guardian."))
      end
    end

    def finish_adult
      if participant_event.emergency_contacts.empty?
        return Result.failure("Please add at least one emergency contact before submitting.", code: :emergency_contact_missing)
      end

      participant_event.safeguarding_info || participant_event.create_safeguarding_info!

      if sending_on_hold? || waiver_participant_portion_signed?
        # Signed during the documents step: if DocuSeal has finished with it
        # the sync above completed them; if not, its webhook will.
        Result.success(outcome: :done)
      else
        trigger_adult_waiver
        Result.success(outcome: :sign_waiver,
          notice: completion_notice("Almost done! Please sign the waiver to complete your registration."))
      end
    end

    def update_user_name
      participant = participant_event.participant
      display_name = [ participant.preferred_name.presence || participant.legal_first_name, participant.legal_last_name ].compact.join(" ")
      @user.update!(name: display_name) if display_name.present?
    end

    # Marks the UM declaration pending on submit. The reviewer email itself only
    # goes out once the guardian has double-confirmed the airline booking
    # (see ParticipantEvent#request_um_review!) — usually from the guardian
    # portal, but here too in case the guardian confirmed before resubmission.
    def request_um_review
      return unless participant_event.unaccompanied_minor_declared?

      participant_event.update!(um_status: :pending) if participant_event.um_none?
      participant_event.request_um_review!
    end

    def waiver_participant_portion_signed?
      participant_event.consents.any? { |c| c.consent_type == "waiver" && c.participant_portion_signed? }
    end

    def trigger_adult_waiver
      consent = participant_event.find_or_create_consent!(:waiver) do |c|
        c.status = :pending
      end

      if consent.failed?
        return unless Docuseal::WaiverTemplate.retry_failed?(consent)

        consent.update!(status: :pending, failure_reason: nil)
        DocusealJobs::CreateAdultWaiverJob.perform_later(consent.id)
      elsif !consent.signed? && consent.docuseal_participant_slug.blank?
        # perform_later: the DocuSeal round-trip must not block the submit
        # request. The waiver page shows a brief "preparing" state until the
        # job has stored the signing slug.
        DocusealJobs::CreateAdultWaiverJob.perform_later(consent.id)
      end
    end

    def trigger_minor_waiver
      guardian_participant_event = participant_event.guardian_participant_events.first
      return unless guardian_participant_event

      consent = participant_event.find_or_create_consent!(:waiver) do |c|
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

    def send_guardian_invites
      return if event.guardian_invites_locked?

      participant_event.guardian_participant_events.each do |gpe|
        next if gpe.invite_token_sent_at.present?

        GuardianMailer.invitation(guardian_participant_event: gpe).deliver_later
      end
    end
  end
end
