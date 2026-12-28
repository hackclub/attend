module DocusealJobs
  class CreateCustomDocumentJob < ApplicationJob
    queue_as :default

    # initiated_by tells us which side is currently on a signing page; it
    # controls whether DocuSeal emails the guardian their signing link.
    def perform(consent_id, initiated_by = "participant")
      consent = Consent.find(consent_id)
      return if consent.signed? || consent.voided?
      # Idempotency: the signing page may enqueue this again while an earlier
      # run is in flight — never create a second DocuSeal submission.
      return if consent.docuseal_envelope_id.present?

      custom_document = consent.custom_document
      return unless custom_document
      # Physical documents are signed on paper and never touch DocuSeal.
      return if custom_document.physical?

      participant_event = consent.participant_event
      participant = participant_event.participant
      guardian_participant_event = consent.guardian_participant_event || participant_event.guardian_participant_events.first
      guardian = guardian_participant_event&.guardian
      event = participant_event.event

      if custom_document.signed_by_guardian? && guardian.nil?
        consent.update!(status: :failed, failure_reason: "no_guardian_available")
        return
      end

      # A minor's guardian signs the same form, and can't be added to one that
      # already exists. The consent stays pending until they're on file; opening
      # the document after that creates the form.
      return if custom_document.guardian_signs? && guardian.nil? && participant_event.requires_guardian?

      signers = resolve_signers(custom_document, guardian)

      client = Docuseal::Client.for(consent)
      template = client.get_template(custom_document.docuseal_template_id)
      if Docuseal::DefaultTemplateSetup.made_for_another_event?(template, event)
        consent.update!(status: :failed, failure_reason:
          "template_from_another_event: DocuSeal template #{custom_document.docuseal_template_id} was made for another event")
        return
      end

      submitter_roles = template["submitters"]&.map { |s| s["name"] } || []

      participant_role, guardian_role = custom_document.signer_roles(submitter_roles, signers: signers)

      context = {
        participant: participant,
        guardian: guardian,
        emergency_contacts: guardian_participant_event&.emergency_contacts&.order(:priority),
        event: event
      }
      field_mapper = custom_document.field_mapper

      submitters = signers.map do |signer|
        if signer == :participant
          {
            role: participant_role,
            email: participant.email,
            name: participant.full_name,
            fields: field_mapper.build_fields_for_role(role: participant_role, context: context, template: template),
            # Participants sign embedded in Attend, so DocuSeal shouldn't email them.
            send_email: false
          }
        else
          {
            role: guardian_role,
            email: guardian.email,
            name: guardian.full_name,
            fields: field_mapper.build_fields_for_role(role: guardian_role, context: context, template: template),
            # A guardian on the portal signs embedded right away. DocuSeal's
            # next-signer email never actually arrives on our instance, so the
            # webhook emails the guardian once the participant has signed.
            # Not before the participant has verified their identity: the
            # guardian is invited to their portal when they submit.
            send_email: initiated_by != "guardian" && !event.emails_paused? &&
              !participant_event.guardian_waiting_for_identity_verification?
          }
        end
      end

      result = client.create_submission(
        template_id: custom_document.docuseal_template_id,
        send_email: false,
        order: "preserved",
        submitters: submitters,
        metadata: {
          consent_id: consent.id,
          consent_type: consent.consent_type,
          custom_document_id: custom_document.id,
          participant_event_id: consent.participant_event_id
        }
      )

      participant_submitter = result.find { |s| s["role"] == participant_role } if signers.include?(:participant)
      guardian_submitter = result.find { |s| s["role"] == guardian_role } if signers.include?(:guardian)

      consent.update!(
        status: :sent,
        docuseal_envelope_id: result.first&.dig("submission_id"),
        docuseal_template_id: custom_document.docuseal_template_id,
        docuseal_participant_slug: participant_submitter&.dig("slug"),
        docuseal_guardian_slug: guardian_submitter&.dig("slug"),
        guardian_participant_event: signers.include?(:guardian) ? guardian_participant_event : consent.guardian_participant_event,
        pending_on: signers.first.to_s,
        sent_at: Time.current
      )
    rescue Docuseal::RateLimitError
      Rails.logger.warn("Docuseal rate limit hit, retrying in 30 seconds")
      self.class.set(wait: 30.seconds).perform_later(consent_id, initiated_by)
    rescue Docuseal::ValidationError => e
      consent.update!(status: :failed, failure_reason: "validation_error: #{e.message}")
      Rails.logger.error("Docuseal validation error: #{e.message}")
    rescue Docuseal::Error => e
      consent.update!(status: :failed, failure_reason: "docuseal_error: #{e.message}")
      Rails.logger.error("Docuseal custom document failed for consent #{consent_id}: #{e.message}")
      raise
    end

    private

    # Which parties end up on the DocuSeal submission. Dual-signer documents
    # fall back to participant-only for adults, who have no guardian.
    def resolve_signers(custom_document, guardian)
      case custom_document.signer_type
      when "participant"
        [ :participant ]
      when "guardian"
        [ :guardian ]
      when "participant_and_guardian", "minor_and_guardian"
        guardian ? [ :participant, :guardian ] : [ :participant ]
      end
    end
  end
end
