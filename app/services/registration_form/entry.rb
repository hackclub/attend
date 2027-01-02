module RegistrationForm
  # Finds the registration a signed-in person has for an event, or starts it.
  #
  # The rules are the web wizard's (OnboardingController#load_participant_event):
  # a registration made by an invitation or an import moves onto the person's
  # own record the first time they open it, one that is held or inactive stays
  # shut, and someone with no invitation doesn't get in.
  #
  # `register: true` is for an event's own registration site, whose API key
  # could invite the person anyway: it starts a registration for someone who
  # has none.
  class Entry
    Outcome = Data.define(:participant_event, :refusal, :message) do
      def ok? = refusal.nil?
    end

    # Email-based claims require the address verified by this sign-in, not
    # the account's cached email, which may now belong to someone else.
    def initialize(user:, event:, verified_email:, register: false)
      @user = user
      @event = event
      @verified_email = verified_email
      @register = register
    end

    def call
      return refuse(:banned, "This account can't register for events.") if !@user.admin? && Ban.user_banned?(@user)

      participant = find_or_build_participant
      registration = ParticipantEvent.find_by(participant: participant, event: @event)
      registration ||= take_over_invited_registration(participant)
      return @refused if @refused

      registration ||= start_registration(participant)
      return @refused if @refused

      return refuse(:held, held_message) if registration.onboarding_held?

      # Imported and invited participants start as "invited"; opening the
      # form is what starts them.
      registration.transition_to!(:in_progress, cause: :started) if registration.invited?

      Outcome.new(participant_event: registration, refusal: nil, message: nil)
    end

    private

    def refuse(reason, message)
      @refused = Outcome.new(participant_event: nil, refusal: reason, message: message)
    end

    def held_message
      "Registration for #{@event.name} isn't open yet."
    end

    def find_or_build_participant
      participant = @user.participant
      return participant if participant

      # An unclaimed record with this email (a CSV import, say). One that
      # belongs to another account never moves, whatever its email says.
      participant = Participant.unclaimed_with_email(@verified_email, event: @event)
      return participant if participant&.claim!(@user)

      participant = @user.build_participant(email: @verified_email)
      participant.legal_first_name ||= Participant::NAME_PLACEHOLDER
      participant.legal_last_name ||= Participant::NAME_PLACEHOLDER
      participant.save(validate: false)
      participant
    end

    # The registration this event made when it invited or imported them, if
    # it's still on a record of its own.
    def take_over_invited_registration(participant)
      registration = ParticipantEvent.unclaimed_with_email(@verified_email).where(event: @event).order(:created_at).first
      return unless registration

      if registration.inactive?
        refuse(:inactive, "The registration for #{@event.name} isn't active.")
        nil
      elsif registration.onboarding_held?
        refuse(:held, held_message)
        nil
      else
        participant.take_over_registration!(registration)
      end
    end

    def start_registration(participant)
      invitation = Invitation.where(event: @event).for_email(@verified_email).sent
        .where("expires_at > ? OR accepted_at IS NOT NULL", Time.current)
        .order(created_at: :desc).first

      unless invitation || @register
        refuse(:not_invited, "There's no invitation to #{@event.name} for this account.")
        return
      end

      # A birthday already on file that ages them out doesn't block the
      # registration: they're held at the profile section instead.
      registration = ParticipantEvent.create!(
        participant: participant, event: @event, status: :in_progress, onboarding_step: 0, skip_age_check: true
      )

      if invitation&.group_ids.present? && @event.groups_enabled?
        @event.groups.where(id: invitation.group_ids).pluck(:id).each do |group_id|
          GroupMembership.find_or_create_by!(group_id: group_id, participant_event: registration)
        end
        invitation.accept! unless invitation.accepted?
      end

      registration
    rescue ActiveRecord::RecordInvalid => e
      refuse(:invalid, e.record.errors.full_messages.to_sentence)
      nil
    end
  end
end
