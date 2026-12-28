class ParticipantMailer < ApplicationMailer
  def invitation(email:, name: nil, event:, participant: nil, group_ids: nil)
    @participant = participant
    @event = event
    @emailable = participant

    invitation = Invitation.pending.find_or_create_by!(email: (participant&.email || email).downcase, event: event)
    invitation.assign_group_ids!(group_ids) if group_ids.is_a?(Array)
    # This is the moment the participant learns about the event, so it is
    # where the send is recorded — a held invitation stops being held here.
    invitation.mark_sent!

    @first_name = if participant
      participant.greeting_name || "there"
    else
      (name.presence || invitation.name.presence)&.split&.first || email.split("@").first
    end

    @event_name = event.name
    @event_dates = event.formatted_date_range
    @location = invitation_location(event)
    @registration_deadline = invitation_deadline(event)
    @travel_required = event.travel_enabled?
    @accommodation_required = event.accommodation_enabled?
    @guardian_requirement = guardian_requirement(participant, event)
    @onboarding_url = onboarding_url(invitation.token)
    @support_email = event.effective_support_email

    mail(
      to: participant&.email || email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Complete your registration for #{@event_name}",
      reply_to: @support_email
    )
  end

  def travel_update_reminder(participant_event:)
    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant

    @preferred_name = @participant.greeting_name || "there"
    @event_name = @event.name
    @action_link = travel_update_url(participant_event)

    mail(
      to: @participant.email,
      from: "Leo (Hack Club) <leo@hackclub.com>",
      subject: "[#{@event_name}] I don't have your travel info!",
      reply_to: "attend@hackclub.com"
    )
  end

  def waiver_ready(participant_event:)
    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant

    waiver_consent = @participant_event.consents.waiver.first

    # CreateMinorWaiverJob delays this so a participant signing on the waiver
    # page isn't told to sign mid-flow. Returning without calling mail()
    # yields a NullMail, so delivery is a no-op.
    if waiver_consent&.participant_portion_signed?
      Rails.logger.info("[ParticipantMailer] waiver_ready skipped for PE #{participant_event.id}: participant already signed")
      return
    end

    @waiver_link = waiver_consent&.participant_signing_url || waiver_page_url
    completion = RegistrationCompletionPresenter.new(@participant_event, viewer: :participant)
    @waiver_is_final_task = completion.outstanding_tasks.none? do |task|
      task.consent != waiver_consent
    end
    @preferred_name = @participant.greeting_name || "there"
    @event_name = @event.name
    @support_email = @event.effective_support_email

    mail(
      to: @participant.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Sign your waiver for #{@event_name}",
      reply_to: @support_email
    )
  end

  # The event's dates moved after this participant's waiver went out, so it's
  # been voided and re-issued with the new dates (Docuseal::WaiverDateRegeneration).
  # Minors get this from CreateMinorWaiverJob once their submission exists, so
  # it can link straight to DocuSeal; adults get it while theirs is still being
  # created, so it falls back to the waiver page.
  def waiver_dates_changed(participant_event:)
    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant

    @preferred_name = @participant.greeting_name || "there"
    @event_name = @event.name
    @event_dates = @event.formatted_date_range
    @waiver_link = @participant_event.consents.waiver.first&.participant_signing_url || waiver_page_url
    @support_email = @event.effective_support_email

    mail(
      to: @participant.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "#{@event_name} has new dates. Please sign your updated waiver",
      reply_to: @support_email
    )
  end

  def adult_waiver_completion(participant_event:)
    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant

    waiver_consent = @participant_event.consents.waiver.first
    freedom_waiver_consent = @participant_event.consents.freedom_waiver.first

    @event_name = @event.name
    @waiver_link = waiver_consent&.document_url
    @freedom_waiver_link = freedom_waiver_consent&.document_url
    @support_email = @event.effective_support_email

    mail(
      to: @participant.email,
      subject: "Waiver completed for #{@event_name}",
      reply_to: @support_email
    )
  end

  def registration_confirmed(participant_event:)
    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant
    @preferred_name = @participant.greeting_name || "there"
    @event_name = @event.name
    @dashboard_link = event_dashboard_url(participant_event)
    @support_email = @event.effective_support_email

    mail(
      to: @participant.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Your entry ticket is ready for #{@event_name}",
      reply_to: @support_email
    )
  end

  # Every signature is in but the participant never hit submit (see
  # ParticipantEvent#remind_to_submit_if_only_step_left).
  def submission_needed(participant_event:)
    participant_event.reload
    return if participant_event.code_of_conduct_accepted_at.present? ||
      participant_event.complete? || participant_event.withdrawn? || participant_event.rejected?

    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant
    @preferred_name = @participant.greeting_name || "there"
    @event_name = @event.name
    @submit_link = Rails.application.routes.url_helpers.onboarding_url(
      event_id: @event.id, host: default_host, protocol: default_protocol
    )
    @support_email = @event.effective_support_email

    mail(
      to: @participant.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "One step left: submit your registration for #{@event_name}",
      reply_to: @support_email
    )
  end

  def new_document_ready(participant_event:)
    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant

    @pending_documents = participant_event.pending_custom_documents
    @preferred_name = @participant.greeting_name || "there"
    @event_name = @event.name
    @documents_link = event_dashboard_url(participant_event)
    @support_email = @event.effective_support_email

    mail(
      to: @participant.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "A new document needs signing for #{@event_name}",
      reply_to: @support_email
    )
  end

  # The answers a participant can be asked for after they had finished, in
  # the email's words, with the wizard step that collects each.
  INFORMATION_NEEDED = {
    "profile" => [ "your name and date of birth", "profile" ],
    "travel" => [ "your travel plans", "travel" ],
    "accommodation" => [ "your accommodation details", "accommodation" ],
    "health" => [ "your health, dietary and accessibility information", "health" ],
    "guardian_details" => [ "your parent or guardian's details", "guardian" ],
    "emergency_contacts" => [ "an emergency contact", "emergency" ]
  }.freeze

  # A finished registration was reopened by a change to the event (see
  # ResyncRegistrationsJob): it now needs an answer they were never asked
  # for. Checked again at send time, in case it's been filled in since.
  def information_needed(participant_event:)
    participant_event.reload
    return if participant_event.complete? || participant_event.inactive?

    missing = participant_event.registration_requirements.unmet
      .select { |requirement| requirement.kind == :data }
      .filter_map { |requirement| INFORMATION_NEEDED[requirement.key] }
    return if missing.empty?

    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant
    @preferred_name = @participant.greeting_name || "there"
    @event_name = @event.name
    @missing = missing.map(&:first)
    @link = Rails.application.routes.url_helpers.onboarding_step_url(
      step: missing.first.last, event_id: @event.id, host: default_host, protocol: default_protocol
    )
    @support_email = @event.effective_support_email

    mail(
      to: @participant.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "We need a little more information for #{@event_name}",
      reply_to: @support_email
    )
  end

  def slack_link_reminder(participant_event:)
    @participant_event = participant_event
    @participant = participant_event.participant
    @event = participant_event.event
    @emailable = @participant

    @preferred_name = @participant.greeting_name || "there"
    @event_name = @event.name
    @support_email = @event.effective_support_email

    token = @participant_event.signed_id(purpose: :slack_connect)
    @slack_connect_url = slack_connect_url(token, host: default_host, protocol: default_protocol)

    mail(
      to: @participant.email,
      from: email_address_with_name(@support_email, "Hack Club #{@event_name}"),
      subject: "Connect your Slack account for #{@event_name}",
      reply_to: @support_email
    )
  end

  private

  def invitation_location(event)
    [ event.venue_name, event.location_address, event.location_city, event.location_country ]
      .filter_map(&:presence)
      .uniq
      .join(", ")
  end

  def invitation_deadline(event)
    event.registration_close_at&.in_time_zone(event.event_time_zone)&.strftime("%B %-d, %Y at %-I:%M %p %Z")
  end

  def guardian_requirement(participant, event)
    return :unknown_age unless participant&.date_of_birth

    participant.minor_on?(event.starts_at&.in_time_zone(event.event_time_zone)&.to_date || Date.current) ? :minor : :adult
  end

  def onboarding_url(token)
    Rails.application.routes.url_helpers.onboarding_url(
      host: default_host,
      protocol: default_protocol,
      invite: token
    )
  end

  def event_dashboard_url(participant_event)
    Rails.application.routes.url_helpers.dashboard_event_url(
      participant_event,
      host: default_host,
      protocol: default_protocol
    )
  end

  def travel_update_url(participant_event)
    Rails.application.routes.url_helpers.dashboard_event_travel_edit_url(
      participant_event,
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

  def waiver_page_url
    Rails.application.routes.url_helpers.onboarding_waiver_url(
      event_id: @participant_event.event_id,
      host: default_host,
      protocol: default_protocol
    )
  end
end
