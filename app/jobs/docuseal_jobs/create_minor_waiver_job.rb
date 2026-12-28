module DocusealJobs
  class CreateMinorWaiverJob < ApplicationJob
    include WaiverJobErrors

    queue_as :default

    # dates_changed: the waiver replaces one voided because the event's dates
    # moved (Docuseal::WaiverDateRegeneration), so the teen's email says why.
    def perform(consent_id, dates_changed: false)
      consent = Consent.find(consent_id)
      return if consent.signed? || consent.voided?
      # Idempotency: the waiver page may enqueue this again while an earlier
      # run is in flight — never create a second DocuSeal submission.
      return if consent.docuseal_participant_slug.present?

      participant_event = consent.participant_event
      guardian_participant_event = consent.guardian_participant_event || participant_event.guardian_participant_events.first
      return unless guardian_participant_event

      participant = participant_event.participant
      guardian = guardian_participant_event.guardian
      emergency_contacts = guardian_participant_event.emergency_contacts.order(:priority)
      event = participant_event.event

      client = Docuseal::Client.for(consent)
      template_id = Docuseal::WaiverTemplate.id_for_consent(consent, kind: :minor_waiver)
      return fail_unconfigured_template!(consent, :minor_waiver) if template_id.blank?

      # Fetch template to get correct role and field names (varies by template)
      template = client.get_template(template_id)
      return fail_foreign_template!(consent, template_id) if foreign_template?(template, consent)

      Rails.logger.info("DocuSeal template response keys: #{template.keys}")
      Rails.logger.info("DocuSeal template fields raw: #{template['fields'].inspect}")
      submitter_roles = template["submitters"]&.map { |s| s["name"] } || []
      template_fields = template["fields"]&.map { |f| f["name"] } || []
      Rails.logger.info("DocuSeal parsed template_fields: #{template_fields.inspect}")

      guardian_role = submitter_roles.find { |r| r.downcase.include?("guardian") } || "Legal Guardian"
      attendee_role = submitter_roles.find { |r| r.downcase.include?("attendee") } || "Attendee"

      # Build context for field mapping
      context = {
        participant: participant,
        guardian: guardian,
        emergency_contacts: emergency_contacts,
        event: event
      }

      # Try to use configured field mappings, fallback to fuzzy matching
      field_mapper = Docuseal::FieldMapper.new(event: event, template_type: "waiver")

      if field_mapper.has_mappings?
        Rails.logger.info("DocuSeal using configured field mappings for waiver")
        attendee_field_values = field_mapper.build_fields_for_role(role: attendee_role, context: context, template: template)
        guardian_field_values = field_mapper.build_fields_for_role(role: guardian_role, context: context, template: template)
      else
        Rails.logger.info("DocuSeal using fuzzy field matching (no configured mappings)")
        attendee_field_values = attendee_fields_fuzzy(participant, template_fields)
        guardian_field_values = guardian_fields_fuzzy(guardian, template_fields)
      end

      result = client.create_submission(
        template_id: template_id,
        send_email: false,
        order: "preserved",
        submitters: [
          {
            role: attendee_role,
            email: participant.email,
            name: participant.full_name,
            fields: attendee_field_values
          },
          {
            role: guardian_role,
            email: guardian.email,
            name: guardian.full_name,
            fields: guardian_field_values
          }
        ],
        metadata: {
          consent_id: consent.id,
          consent_type: consent.consent_type,
          participant_event_id: consent.participant_event_id,
          guardian_participant_event_id: guardian_participant_event.id
        }
      )

      participant_submitter = result.find { |s| s["role"] == attendee_role } || result[0]
      guardian_submitter = result.find { |s| s["role"] == guardian_role } || result[1]

      consent.update!(
        status: :sent,
        docuseal_envelope_id: participant_submitter["submission_id"],
        docuseal_participant_slug: participant_submitter["slug"],
        docuseal_guardian_slug: guardian_submitter["slug"],
        guardian_participant_event: guardian_participant_event,
        pending_on: "participant",
        sent_at: Time.current
      )

      # Send email to teen with their signing link. waiver_ready is delayed
      # because the teen is usually on the waiver page signing right now; the
      # mailer skips it if they've signed by the time it goes out.
      if dates_changed
        ParticipantMailer.waiver_dates_changed(participant_event: participant_event).deliver_later
      else
        ParticipantMailer.waiver_ready(participant_event: participant_event).deliver_later(wait: 10.minutes)
      end
    rescue Docuseal::RateLimitError => e
      Rails.logger.warn("Docuseal rate limit hit, retrying in 30 seconds")
      self.class.set(wait: 30.seconds).perform_later(consent_id, dates_changed: dates_changed)
    rescue Docuseal::ValidationError => e
      consent.update!(status: :failed, failure_reason: "validation_error: #{e.message}")
      Rails.logger.error("Docuseal validation error: #{e.message}")
    rescue Docuseal::NotFoundError
      fail_missing_template!(consent, template_id)
    rescue *WaiverJobErrors::TRANSIENT_ERRORS
      raise # retry_on backs off and retries
    rescue Docuseal::Error => e
      consent.update!(status: :failed, failure_reason: "docuseal_error: #{e.message}")
      Rails.logger.error("Docuseal minor waiver failed for consent #{consent_id}: #{e.message}")
      raise
    end

    private

    # Fallback fuzzy matching for backwards compatibility
    def guardian_fields_fuzzy(guardian, template_fields)
      fields = []

      name_field = template_fields.find { |f| f.downcase.include?("guardian") && f.downcase.include?("name") && !f.downcase.include?("phone") } ||
                   template_fields.find { |f| f.downcase.include?("parent") && f.downcase.include?("name") && !f.downcase.include?("phone") }
      fields << { name: name_field, default_value: guardian.full_name, readonly: true } if name_field

      phone_field = template_fields.find { |f| f.downcase.include?("guardian") && f.downcase.include?("phone") } ||
                    template_fields.find { |f| f.downcase.include?("parent") && f.downcase.include?("phone") }
      fields << { name: phone_field, default_value: guardian.phone, readonly: true } if phone_field

      fields
    end

    def attendee_fields_fuzzy(participant, template_fields)
      fields = []

      name_field = template_fields.find { |f| f.downcase.include?("attendee") && f.downcase.include?("name") && !f.downcase.include?("phone") && !f.downcase.include?("emergency") }
      fields << { name: name_field, default_value: participant.full_name, readonly: true } if name_field

      phone_field = template_fields.find { |f| f.downcase.include?("attendee") && f.downcase.include?("phone") }
      fields << { name: phone_field, default_value: participant.phone, readonly: true } if phone_field

      dob_field = template_fields.find { |f| f.downcase.include?("birth") || f.downcase.include?("dob") }
      fields << { name: dob_field, default_value: participant.date_of_birth&.strftime("%Y-%m-%d"), readonly: true } if dob_field && participant.date_of_birth

      fields
    end
  end
end
