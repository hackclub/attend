# The hosted signing page for an event that runs its own registration site.
#
# Everything else a participant fills in can live on the event's site, but a
# signature is taken here, on Attend, in the event's branding. The site asks
# the Registration API for a signing session and sends the participant to its
# URL; when they're done they go back to the address the site gave.
#
# The token in the path is the whole credential, as a guardian's portal link
# is. It reaches this registration's documents and nothing else: no Attend
# session is started, so arriving here never signs anyone in.
class RegistrationSigningController < ApplicationController
  include PhysicalDocumentUploads
  include ServesPrivateFiles
  include DocusealStatusPolling

  skip_before_action :set_current_attributes

  before_action :load_signing_context
  before_action :send_back_if_inactive

  def show
    form = documents_form
    @documents_paused = form.paused?
    @missing_guardian = form.missing_guardian?

    form.prepare!
    form.sync_pending!

    @documents = form.entries
    pending = @documents.reject(&:signed?)
    electronic_pending = pending.reject(&:physical?)
    @physical_pending = pending.select(&:physical?)
    @current_document = electronic_pending.find { |d| d.consent&.docuseal_participant_slug.present? && !d.consent.failed? }
    @documents_preparing = @current_document.nil? && !form.blocked? &&
      electronic_pending.any? { |d| d.consent.nil? || (!d.consent.failed? && d.consent.docuseal_participant_slug.blank?) }
    @all_documents_signed = pending.empty?
  end

  # Polled by the page while a document is outstanding: see
  # OnboardingController#documents_status.
  def status
    consents = documents_form.pollable_consents
    consents.each { |c| sync_from_docuseal_throttled(c) unless c.participant_portion_signed? }

    render json: { signed_consent_ids: consents.select(&:participant_portion_signed?).map { |c| c.id.to_s }.sort }
  end

  # Fired when an embedded DocuSeal form completes (or to retry a failed
  # one). Synced from DocuSeal rather than trusting the browser.
  def document_signed
    consent = @participant_event.consents.find(params[:consent_id])

    if params[:retry] == "1" && consent.failed?
      consent.update!(status: :pending, failure_reason: nil, docuseal_envelope_id: nil,
                      docuseal_participant_slug: nil, docuseal_guardian_slug: nil)
    else
      consent.sync_from_docuseal!
    end

    redirect_to registration_signing_path(token: @token)
  end

  # A photo or scan of a document signed on paper.
  def upload
    consent = physical_consent
    return redirect_to(registration_signing_path(token: @token), alert: "This document can't be uploaded.") unless consent
    return redirect_to(registration_signing_path(token: @token), notice: "This document is already confirmed.") if consent.signed?

    error = attach_physical_uploads(consent, params.dig(:consent, :physical_uploads)) do
      consent.mark_physical_uploaded_by_participant!
    end
    return redirect_to(registration_signing_path(token: @token), alert: error) if error

    redirect_to registration_signing_path(token: @token), notice: "\"#{consent.custom_document.name}\" uploaded."
  end

  def physical_upload
    consent = physical_consent
    return head :not_found unless consent

    send_private_file(consent.physical_uploads.attachments.find(params[:upload_id]))
  end

  def remove_upload
    consent = physical_consent
    unless consent && remove_physical_upload_attachment(consent, params[:upload_id])
      return redirect_to(registration_signing_path(token: @token), alert: "This upload can no longer be removed.")
    end

    redirect_to registration_signing_path(token: @token), notice: "Upload removed."
  end

  # Back to the event's own site. The link has done its job, so it stops
  # working: the address may sit in a browser's history.
  def finish
    @signing_token.revoke!
    redirect_to @signing_token.return_url, allow_other_host: true, status: :see_other
  end

  private

  def load_signing_context
    @token = params[:token]
    @signing_token = RegistrationToken.find_by_token(@token, purpose: :signing)
    return render(:expired, status: :not_found) unless @signing_token

    @participant_event = @signing_token.participant_event
    @event = @participant_event.event
    # The address was checked when the link was made. Checked again here, so
    # an origin the event has since removed stops being somewhere to send
    # people.
    return render(:expired, status: :not_found) unless @event.registration_site_url?(@signing_token.return_url)

    @page_brand = @event.brand_theme
    @return_url = @signing_token.return_url
    Current.user = @signing_token.user
    Current.event = @event
  end

  def send_back_if_inactive
    return unless @participant_event.withdrawn? || @participant_event.rejected?

    render :expired, status: :not_found
  end

  def documents_form
    @documents_form ||= RegistrationForm::Documents.new(@participant_event)
  end

  def physical_consent
    consent = @participant_event.consents.find(params[:consent_id])
    document = consent.custom_document
    consent if document&.physical? && document.participant_signs? && !consent.withdrawn?
  end

  def user_for_paper_trail
    @signing_token&.user_id
  end
end
