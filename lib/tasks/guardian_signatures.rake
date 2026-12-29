namespace :guardian_signatures do
  desc <<~DESC
    Find minors' documents that count as signed without the guardian's part.

    A document both must sign used to go out with the participant as its only
    signer when it was opened before a guardian was on file, and counted as
    signed once they had signed it. New ones wait for the guardian. This lists
    the ones already signed that way, and can put them back to be signed again
    by both. Registrations with no guardian on file yet, and events that have
    ended, are left alone.

    ENV:
      EVENT=<slug>   only this event (default: every event that hasn't ended)
      APPLY=1        actually re-issue, emailing each participant (default: dry run)
  DESC
  task reissue_missing: :environment do
    apply = ENV["APPLY"] == "1"

    scope = Consent.signed
      .joins(:custom_document, participant_event: :event)
      .where(custom_documents: { archived_at: nil }, docuseal_guardian_slug: nil, guardian_participant_event_id: nil,
        guardian_signed_at: nil, withdrawn_at: nil)
      .where.not(docuseal_envelope_id: nil)
      .where.not(participant_events: { status: %w[withdrawn rejected] })
      .where("events.ends_at IS NULL OR events.ends_at > ?", Time.current)
    scope = scope.where(events: { slug: ENV.fetch("EVENT") }) if ENV["EVENT"].present?

    PaperTrail.request.whodunnit = "rake guardian_signatures:reissue_missing"

    found = scope.includes(:custom_document, participant_event: [ :event, :participant ]).select(&:lacks_guardian_signer?)
    puts "#{found.size} document#{'s' unless found.size == 1} signed without the guardian (apply=#{apply})"

    found.each do |consent|
      participant_event = consent.participant_event
      label = "#{participant_event.event.slug}: registration #{participant_event.id}, \"#{consent.custom_document.name}\""

      if participant_event.guardian_participant_events.none?
        puts "  #{label}: no guardian on file, left as is"
      elsif apply
        consent.reset_for_reissue!
        DocusealJobs::CreateCustomDocumentJob.perform_later(consent.id)
        ParticipantMailer.new_document_ready(participant_event: participant_event).deliver_later
        puts "  #{label}: re-issued"
      else
        puts "  #{label}: would re-issue"
      end
    end
  end
end
