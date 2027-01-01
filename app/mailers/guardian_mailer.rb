class GuardianMailer < ApplicationMailer
  def invitation(guardian_participant_event:)
    @guardian_participant_event = guardian_participant_event
    @guardian = guardian_participant_event.guardian
    @participant = guardian_participant_event.participant_event.participant
    @event = guardian_participant_event.participant_event.event
    @emailable = @guardian

    # Last line of defense: callers check this too, but a job enqueued just
    # before the lock flipped would otherwise still send. Returning without
    # calling mail() yields a NullMail, so delivery is a no-op.
    if @event.guardian_invites_locked?
      Rails.logger.info("[GuardianMailer] invitation skipped for GPE #{guardian_participant_event.id}: guardian invites locked for event #{@event.id}")
      return
    end

    # Return before the token is stamped as sent, so the guardian still reads
    # as not invited once email is unpaused.
    return if @event.emails_paused?
    return if guardian_participant_event.participant_event.guardian_waiting_for_identity_verification?

    token = guardian_participant_event.renew_invite_token!

    @first_name = @guardian.legal_first_name
    @child_first_name = @participant.legal_first_name
    @event_name = @event.name
    @location = [ @event.location_city, @event.location_country ].compact.join(", ")
    @portal_url = guardian_portal_url(token)
    @support_email = @event.effective_support_email

    mail(
      to: @guardian.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Complete #{@child_first_name}'s information for #{@event_name}",
      reply_to: @support_email
    )
  end

  # Copied to the participant, so it only ever carries finished documents, as
  # their signed copies. A guardian's signing link must not go in here: until
  # they've signed, whoever opens it answers as them.
  def waiver_completion(guardian_participant_event:)
    @guardian_participant_event = guardian_participant_event
    @guardian = guardian_participant_event.guardian
    @participant_event = guardian_participant_event.participant_event
    @participant = @participant_event.participant
    @event = @participant_event.event
    @emailable = @guardian

    waiver_consent = @participant_event.consents.waiver.signed.first
    freedom_waiver_consent = @participant_event.consents.freedom_waiver.signed.first

    @event_name = @event.name
    @waiver_link = waiver_consent&.document_url
    @freedom_waiver_link = freedom_waiver_consent&.document_url
    @support_email = @event.effective_support_email

    mail(
      to: @guardian.email,
      cc: @participant.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Waiver(s) signed & completed",
      reply_to: @support_email
    )
  end

  def waiver_signing(guardian_participant_event:, consent:)
    @guardian_participant_event = guardian_participant_event
    @guardian = guardian_participant_event.guardian
    @participant_event = guardian_participant_event.participant_event
    @participant = @participant_event.participant
    @event = @participant_event.event
    @emailable = @guardian

    @first_name = @guardian.legal_first_name
    @child_first_name = @participant.legal_first_name
    @event_name = @event.name
    @waiver_link = consent.guardian_signing_url
    # Custom documents go out under their own name; everything else is "the waiver".
    @document_name = consent.custom_document&.name
    @support_email = @event.effective_support_email
    completion = RegistrationCompletionPresenter.new(@participant_event, viewer: :guardian,
      guardian_participant_event: @guardian_participant_event)
    @waiver_is_final_task = completion.outstanding_tasks.none? do |task|
      task.consent != consent
    end

    mail(
      to: @guardian.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "#{@child_first_name} signed #{@document_name ? "\"#{@document_name}\"" : "their waiver"} - your signature needed for #{@event_name}",
      reply_to: @support_email
    )
  end

  # Their child opted into an activity after the guardian had already finished
  # the portal. Nothing brings them back on their own, so this is the only
  # thing that gets the activity's waiver signed.
  def optional_document_added(guardian_participant_event:, custom_document:)
    @guardian_participant_event = guardian_participant_event
    @guardian = guardian_participant_event.guardian
    @participant_event = guardian_participant_event.participant_event
    @participant = @participant_event.participant
    @event = @participant_event.event
    @emailable = @guardian

    if @event.guardian_invites_locked?
      Rails.logger.info("[GuardianMailer] optional_document_added skipped for GPE #{guardian_participant_event.id}: guardian invites locked for event #{@event.id}")
      return
    end

    # Return before the token is stamped as sent, so the guardian still reads
    # as not invited once email is unpaused.
    return if @event.emails_paused?

    token = guardian_participant_event.renew_invite_token!

    @first_name = @guardian.legal_first_name
    @child_first_name = @participant.legal_first_name
    @event_name = @event.name
    @document_name = custom_document.name
    @physical = custom_document.physical?
    @participant_uploads_first = custom_document.physical? && custom_document.participant_signs?
    @document_url = guardian_portal_document_url(token, custom_document)
    @support_email = @event.effective_support_email

    mail(
      to: @guardian.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "#{@child_first_name} signed up for an optional activity at #{@event_name} - your signature needed",
      reply_to: @support_email
    )
  end

  # A new link for a guardian who opened one that had expired. Only ever sent
  # to the address on file.
  def fresh_link(guardian_participant_event:)
    @guardian = guardian_participant_event.guardian
    @participant_event = guardian_participant_event.participant_event
    @participant = @participant_event.participant
    @event = @participant_event.event
    @emailable = @guardian

    return if @event.guardian_invites_locked? || @event.emails_paused?
    return if @participant_event.withdrawn? || @participant_event.rejected?
    return if @participant_event.guardian_waiting_for_identity_verification?

    @first_name = @guardian.legal_first_name
    @child_first_name = @participant.legal_first_name
    @event_name = @event.name
    @portal_url = guardian_portal_url(guardian_participant_event.renew_invite_token!)
    @support_email = @event.effective_support_email

    mail(
      to: @guardian.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Your new guardian portal link for #{@event_name}",
      reply_to: @support_email
    )
  end

  def waiver_reset(guardian_participant_event:, waiver_type:)
    @guardian_participant_event = guardian_participant_event
    @guardian = guardian_participant_event.guardian
    @participant_event = guardian_participant_event.participant_event
    @participant = @participant_event.participant
    @event = @participant_event.event
    @emailable = @guardian

    # Return before the link is replaced, or email being paused would leave the
    # guardian with no working one.
    return if @event.emails_paused?

    token = guardian_participant_event.renew_invite_token!

    @first_name = @guardian.legal_first_name
    @child_first_name = @participant.legal_first_name
    @event_name = @event.name
    @waiver_type = waiver_type
    @waiver_type_name = waiver_type == :freedom_waiver ? "Freedom Waiver" : "Waiver"
    @portal_url = guardian_portal_url(token)
    @support_email = @event.effective_support_email

    mail(
      to: @guardian.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Action Required: Please re-sign #{@child_first_name}'s #{@waiver_type_name} for #{@event_name}",
      reply_to: @support_email
    )
  end

  # The event's dates moved after this guardian's waivers went out, so they've
  # been voided and re-issued with the new dates (Docuseal::WaiverDateRegeneration).
  # One email covers every waiver that was re-issued.
  def waiver_dates_changed(guardian_participant_event:, waiver_types:)
    @guardian_participant_event = guardian_participant_event
    @guardian = guardian_participant_event.guardian
    @participant_event = guardian_participant_event.participant_event
    @participant = @participant_event.participant
    @event = @participant_event.event
    @emailable = @guardian

    return if @event.emails_paused? # as in #waiver_reset

    token = guardian_participant_event.renew_invite_token!

    @first_name = @guardian.legal_first_name
    @child_first_name = @participant.legal_first_name
    @event_name = @event.name
    @event_dates = @event.formatted_date_range
    @waiver_types = waiver_types.map(&:to_sym)
    @waiver_names = @waiver_types.map { |type| type == :freedom_waiver ? "Freedom Waiver" : "Waiver" }.to_sentence
    # The main waiver is signed by the participant first; the guardian's turn
    # comes once they have.
    @participant_signs_first = @waiver_types.include?(:waiver)
    @portal_url = guardian_portal_url(token)
    @support_email = @event.effective_support_email

    mail(
      to: @guardian.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Action Required: #{@event_name} has new dates. Please re-sign #{@child_first_name}'s #{@waiver_names}",
      reply_to: @support_email
    )
  end

  # Sent to the address that was on file when a guardian's email or phone is
  # changed, through their portal link or by staff (Guardians::Update), in case
  # they don't know about it.
  def contact_details_changed(guardian_participant_event:, email:, changed:, by_staff: false)
    @guardian = guardian_participant_event.guardian
    @event = guardian_participant_event.participant_event.event
    @emailable = @guardian

    @event_name = @event.name
    @by_staff = by_staff
    @changed = changed.map { |field| field == "email" ? "email address" : "phone number" }.to_sentence
    @support_email = @event.effective_support_email

    mail(
      to: email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Your contact details for #{@event_name} were changed",
      reply_to: @support_email
    )
  end

  def portal_center_verification(email:, code:, guardian:)
    @code = code
    @emailable = guardian

    mail(
      to: email,
      subject: "#{code} is your Attend verification code"
    )
  end

  def self.should_notify_waiver_completion?(guardian_participant_event:)
    participant_event = guardian_participant_event.participant_event
    event = participant_event.event

    waiver_consent = participant_event.consents.waiver.first
    return false unless waiver_consent&.signed?

    if event.freedom_waivers_enabled?
      freedom_waiver_consent = participant_event.consents.freedom_waiver.first
      return false if freedom_waiver_consent.present? && !freedom_waiver_consent.signed?
    end

    true
  end

  private

  def guardian_portal_url(token)
    Rails.application.routes.url_helpers.guardian_portal_url(
      token: token,
      host: default_host,
      protocol: default_protocol
    )
  end

  def guardian_portal_document_url(token, custom_document)
    Rails.application.routes.url_helpers.guardian_portal_custom_document_url(
      token: token,
      custom_document_id: custom_document.id,
      host: default_host,
      protocol: default_protocol
    )
  end

  def default_host
    ENV.fetch("APP_HOST") { Rails.application.config.action_mailer.default_url_options[:host] || "localhost:3000" }
  end

  def default_protocol
    Rails.env.local? ? "http" : "https"
  end
end
