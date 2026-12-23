# Runs when an event's start moves earlier. Participants who counted as adults
# on the old date and are minors on the new one keep what being an adult gave
# them unless it is taken back: permission to leave alone, the freedom waiver
# granted by default (SafeguardingInfo#set_adult_freedom_defaults), and a
# waiver issued to them to sign without a guardian.
class RestoreMinorSafeguardsJob < ApplicationJob
  queue_as :default

  def perform(event_id, previous_start_date)
    event = Event.find_by(id: event_id)
    return unless event
    # Registrations at an event that has ended are frozen as they stand.
    return if event.ends_at&.past?

    previous_start_date = Date.iso8601(previous_start_date)
    event.participant_events.active.includes(:participant).find_each do |participant_event|
      next unless participant_event.requires_guardian?
      next if participant_event.participant.date_of_birth.blank?
      next if participant_event.participant.minor_on?(previous_start_date)

      restore(participant_event)
    rescue StandardError => e
      # One registration that can't be saved mustn't leave the rest behind.
      Rails.error.report(e, handled: true, context: { participant_event_id: participant_event.id, event_id: event.id })
    end
  end

  private

  def restore(participant_event)
    waiver = participant_event.consent_of_type("waiver")
    waiver = nil unless waiver && issued_without_guardian?(waiver)
    void_submission(waiver) if waiver

    SyncsRegistration.suspended do
      ParticipantEvent.transaction do
        reset_safeguarding(participant_event)
        waiver&.reset_for_reissue!
      end
    end
    participant_event.sync_status!(cause: :settings_changed, actor: nil)
  end

  def reset_safeguarding(participant_event)
    info = participant_event.safeguarding_info
    return unless info

    info.update!(can_leave_unaccompanied: false, freedom_waiver_granted: guardian_granted_freedom?(participant_event, info))
  end

  # What the guardian chose when they signed the freedom waiver, if they did.
  # The adult default may have overwritten it since, so it is read as it stood
  # just after the signature came in.
  def guardian_granted_freedom?(participant_event, info)
    signed_at = participant_event.consent_of_type("freedom_waiver")&.then { |consent| consent.signed_at if consent.signed? }
    return false unless signed_at

    info.paper_trail.version_at(signed_at + 1.minute)&.freedom_waiver_granted || false
  end

  # A linked guardian doesn't count: the link is made before the waiver is
  # issued, and stays when CreateAdultWaiverJob then issues it without them.
  def issued_without_guardian?(waiver)
    return false if waiver.docuseal_guardian_slug.present? || waiver.guardian_signed?

    waiver.signed? || waiver.docuseal_envelope_id.present? || waiver.docuseal_participant_slug.present?
  end

  # Best effort, as in Docuseal::WaiverDateRegeneration: the old link should
  # stop working, but DocuSeal being down mustn't keep the waiver valid.
  def void_submission(waiver)
    return if waiver.docuseal_envelope_id.blank?

    Docuseal::Client.for(waiver).archive_submission(waiver.docuseal_envelope_id)
  rescue Docuseal::Error, Faraday::Error, ArgumentError => e
    Rails.logger.warn("[RestoreMinorSafeguardsJob] Couldn't archive DocuSeal submission for consent #{waiver.id}: #{e.message}")
  end
end
