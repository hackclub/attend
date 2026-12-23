module DocusealJobs
  # Closes a DocuSeal form Attend no longer uses, so the signing links already
  # sent out for it stop working. Takes the submission's own id and host: the
  # consent has been cleared, or points at a newer form, by the time this runs.
  class ArchiveSubmissionJob < ApplicationJob
    queue_as :default

    # Docuseal::Error's file defines its subclasses, so name it first.
    ERRORS = [ Docuseal::Error, Faraday::Error ].freeze

    retry_on(*ERRORS, wait: :polynomially_longer, attempts: 10) do |job, error|
      Rails.logger.error("[Docuseal] Couldn't archive submission #{job.arguments.first}: #{error.message}")
      Rails.error.report(error, handled: true, context: { docuseal_submission_id: job.arguments.first })
    end
    discard_on(Docuseal::NotFoundError) # already gone

    def perform(submission_id, docuseal_host)
      Docuseal::Client.new(host: docuseal_host).archive_submission(submission_id)
    end
  end
end
