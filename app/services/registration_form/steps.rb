module RegistrationForm
  # The parts of a registration a participant fills in, in order, and which
  # of them they may change right now.
  #
  # The web wizard walks these as steps; the Registration API offers them as
  # sections. Both ask here, so an event's modules and a participant's age
  # decide the same list for each.
  class Steps
    BASE = %w[profile travel accommodation health].freeze
    GUARDIAN = "guardian"
    EMERGENCY = "emergency"
    ACCOUNTS = "accounts"
    DOCUMENTS = "documents"
    REVIEW = "review"

    # The step that fills in each requirement a participant can be missing
    # after they've submitted.
    STEP_FOR_MISSING_REQUIREMENT = {
      "profile" => "profile",
      "travel" => "travel",
      "accommodation" => "accommodation",
      "health" => "health",
      "guardian_details" => GUARDIAN
    }.freeze

    attr_reader :participant_event

    def initialize(participant_event)
      @participant_event = participant_event
    end

    def list
      @list ||= begin
        steps = BASE.dup
        steps.delete("travel") unless event.travel_enabled?
        steps.delete("accommodation") unless event.accommodation_enabled?
        steps << (participant_event.requires_guardian? ? GUARDIAN : EMERGENCY)
        steps << ACCOUNTS if event.account_linking_step?
        steps << DOCUMENTS
        steps << REVIEW
        steps
      end
    end

    def include?(step) = list.include?(step)

    def all_complete?
      participant_event.onboarding_step >= list.length - 1
    end

    # Accepting the code of conduct is what submitting means.
    def submitted?
      participant_event.code_of_conduct_accepted_at.present?
    end

    # Once submitted, a minor's answers are what their guardian is signing
    # for, and a complete registration is what the ticket was issued on.
    def locked?
      submitted? && (participant_event.complete? || participant_event.requires_guardian?)
    end

    # The one step a locked registration gets back: something of theirs is
    # missing (a guardian never linked, an answer removed, a module the event
    # switched on since). The rest is still what they submitted.
    def reopened_step
      return if participant_event.complete?

      missing_step_after_submission || (GUARDIAN if guardian_never_contacted?)
    end

    def missing_step_after_submission
      blocking = participant_event.registration_requirements.blocking
      return unless blocking&.kind == :data

      step = STEP_FOR_MISSING_REQUIREMENT[blocking.key]
      step if include?(step)
    end

    # A guardian is on file but nothing has gone to them: no waiver was
    # prepared and no invitation sent. That is a guardian added after the
    # participant submitted whose step was never saved for real. Autosave
    # creates the guardian as the form is typed, which meets the requirement
    # before the participant presses continue, so the step has to stay open
    # past that point or the submission could never resume. Not while sending
    # is on hold, though: nothing goes out to anyone's guardian then.
    def guardian_never_contacted?
      return false unless participant_event.requires_guardian?
      return false if event.guardian_invites_locked? || Setting.waiver_sending_paused?

      links = participant_event.guardian_participant_events
      links.any? &&
        links.none? { |link| link.invite_token_sent_at.present? || link.completed? } &&
        participant_event.consent_of_type("waiver").nil?
    end

    # Whether the participant may change this step now.
    def editable?(step)
      return false unless include?(step)
      return false if participant_event.withdrawn? || participant_event.rejected?
      return step == "profile" if participant_event.too_old_for_event?
      return true unless locked?

      reopened_step == step
    end

    # Linked accounts the event requires that the participant hasn't
    # connected. A provider without OAuth credentials can't be connected, so
    # it never blocks anyone.
    def missing_required_accounts
      required = event.required_account_providers.select { |provider| AccountLinking.available?(provider) }
      return [] if required.empty?

      required - participant_event.participant.connected_accounts.pluck(:provider)
    end

    # Where the participant's identity verification stands with Hack Club
    # Auth, or nil when nothing depends on it: the event doesn't require it,
    # or they have already submitted.
    def identity_verification_status(fresh: false)
      return if submitted? || !event.identity_verification_required?

      HackClubAuth::Verification.new(participant_event.participant.user).status(fresh: fresh)
    end

    private

    def event = participant_event.event
  end
end
