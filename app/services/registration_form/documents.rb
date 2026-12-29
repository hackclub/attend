module RegistrationForm
  # The documents a participant signs themselves: the event waiver and any
  # custom documents that apply to them. Getting one ready means asking
  # DocuSeal for a submission, which happens in a job.
  class Documents
    Entry = Data.define(:name, :consent, :custom_document) do
      def physical? = custom_document&.physical? || false
      def signed? = consent&.participant_portion_signed? || false
      def key = custom_document ? custom_document.id : "waiver"
    end

    attr_reader :participant_event

    def initialize(participant_event)
      @participant_event = participant_event
    end

    # Nothing can be signed while waivers are paused or guardian invites are
    # locked. The registration can still be submitted; documents follow.
    def paused?
      Setting.waiver_sending_paused? || event.guardian_invites_locked?
    end

    # A minor's waiver names their guardian, so it can't be prepared first.
    def missing_guardian?
      participant_event.requires_guardian? && participant_event.guardian_participant_events.empty?
    end

    def blocked? = paused? || missing_guardian?

    # Creates the consents and queues the DocuSeal submissions. Safe to call
    # on every visit: each is only made once.
    def prepare!
      return if blocked?

      prepare_waiver!
      ensure_custom_document_consents_exist
    end

    # Just the event waiver, for the page that signs only that.
    def prepare_waiver!
      if participant_event.requires_guardian?
        guardian_participant_event = participant_event.guardian_participant_events.first
        return unless guardian_participant_event

        consent = participant_event.find_or_create_consent!(:waiver) do |c|
          c.status = :pending
          c.guardian_participant_event = guardian_participant_event
        end

        if consent.docuseal_participant_slug.blank? && !consent.signed? && !consent.failed?
          DocusealJobs::CreateMinorWaiverJob.perform_later(consent.id)
        end
      else
        consent = participant_event.find_or_create_consent!(:waiver) do |c|
          c.status = :pending
        end

        if consent.docuseal_participant_slug.blank? && !consent.signed? && !consent.failed?
          DocusealJobs::CreateAdultWaiverJob.perform_later(consent.id)
        end
      end
    end

    # Signatures normally land via webhook or the embedded form's completion
    # callback; this also pulls pending ones from DocuSeal so a document
    # signed in another tab shows up.
    def sync_pending!
      participant_event.consents.reload.each do |consent|
        next unless consent.consent_type == "waiver" || consent.custom_document_id.present?

        consent.sync_from_docuseal! if consent.docuseal_envelope_id.present? && !consent.participant_portion_signed?
      end
    end

    # The waiver first, then each custom document the participant signs.
    def entries
      consents = participant_event.consents.reload
      list = [ Entry.new(name: "Event Waiver", consent: consents.find { |c| c.consent_type == "waiver" }, custom_document: nil) ]
      participant_event.applicable_custom_documents.select(&:participant_signs?).each do |document|
        list << Entry.new(name: document.name, consent: consents.find { |c| c.custom_document_id == document.id }, custom_document: document)
      end
      list
    end

    # Optional activity waivers. Offered, but never required.
    def optional_documents
      participant_event.relevant_optional_custom_documents
    end

    # Exactly the consents #entries has a row for, in the same order.
    def pollable_consents
      entries.filter_map(&:consent)
    end

    def all_signed?(list = entries)
      list.all?(&:signed?)
    end

    # Where one entry stands, for a caller that isn't drawing the web page.
    def state_of(entry)
      return "signed" if entry.signed?
      return "paused" if paused?
      return "needs_guardian_details" if missing_guardian?
      return "upload_required" if entry.physical?
      return "failed" if entry.consent&.failed?
      return "ready" if entry.consent&.docuseal_participant_slug.present?

      "preparing"
    end

    private

    def event = participant_event.event

    def ensure_custom_document_consents_exist
      participant_event.applicable_custom_documents.select(&:participant_signs?).each do |document|
        consent = participant_event.consents.find_or_create_by!(consent_type: :custom_document, custom_document: document)
        # Physical documents are signed on paper — no DocuSeal submission.
        next if document.physical?

        consent.restart_with_guardian_signer!

        if consent.docuseal_envelope_id.blank? && !consent.signed? && !consent.failed?
          DocusealJobs::CreateCustomDocumentJob.perform_later(consent.id)
        end
      end
    end
  end
end
