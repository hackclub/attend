module Invitations
  # Invites someone new to an event and puts them on its roster, for the API's
  # POST /participants and the MCP participants_invite tool. The caller checks
  # EventPolicy#invite_participants? first.
  #
  # Refuses anyone banned, already invited or already registered, so asking
  # twice never emails twice.
  class AddToEvent
    # `status` is the HTTP status the API answers a refusal with.
    Result = Data.define(:invitation, :participant_event, :error, :status) do
      def self.refused(error, status = :unprocessable_entity)
        new(invitation: nil, participant_event: nil, error: error, status: status)
      end

      def success? = error.nil?
    end

    def self.call(...) = new(...).call

    # `details` are optional things already known about the person, keyed as the
    # API takes them: preferred_name, date_of_birth, phone, country and
    # Participant::ADDRESS_FIELDS.
    #
    # `deliver: false` records the invitation without emailing it, for an
    # event that sends people to its own registration site. It stays unsent,
    # so releasing held invitations later still emails it.
    def initialize(event:, email:, first_name: nil, last_name: nil, details: {}, deliver: true)
      @deliver = deliver
      @event = event
      @email = email&.strip&.downcase
      @first_name = first_name&.strip
      @last_name = last_name&.strip
      @details = details
    end

    def call
      attributes, details_error = invitee_details
      return Result.refused(details_error) if details_error
      return Result.refused("Email is required") if @email.blank?
      return Result.refused("Invalid email format") unless @email.match?(URI::MailTo::EMAIL_REGEXP)
      return Result.refused("This email is banned from events") if Ban.banned?(@email)

      # One unit: an invitation nobody is on the roster for, or a roster
      # entry nobody was invited to, are both worse than neither.
      result = ActiveRecord::Base.transaction do
        take_turn
        refusal || invite(attributes)
      end

      # Only once both rows are committed. The mail job is enqueued
      # immediately rather than on commit, and the mailer find-or-creates
      # the invitation, so sending from inside the transaction would
      # resurrect and email an invitation the rollback had just undone.
      # Honours the event's hold: while onboarding invitations are held,
      # the invitation is recorded and goes out when they're released.
      result.invitation&.deliver_later if @deliver
      result
    rescue ActiveRecord::RecordInvalid => e
      Result.refused(e.record.errors.full_messages.join(", "))
    end

    private

    # Two requests for the same address at once would both find nobody invited
    # and both send. The second waits here until the first has committed.
    def take_turn
      ActiveRecord::Base.connection.execute(
        ActiveRecord::Base.sanitize_sql([ "SELECT pg_advisory_xact_lock(hashtext(?))", "invite:#{@event.id}:#{@email}" ])
      )
    end

    def refusal
      if (existing = @event.invitations.for_email(@email).first)
        error = existing.held? ? "This email has already been added; its invitation is held" : "An invitation has already been sent to this email"
        return Result.refused(error, :conflict)
      end

      # LOWER() so an attendee stored in another case is still already
      # registered.
      if @event.participants.where("LOWER(participants.email) = ?", @email).exists?
        Result.refused("This email is already registered for this event", :conflict)
      end
    end

    def invite(attributes)
      name = [ @first_name, @last_name ].compact.join(" ").presence
      invitation = Invitation.issue!(event: @event, email: @email, name: name, send: false)
      participant_event = register_invitee(attributes)

      Result.new(invitation: invitation, participant_event: participant_event, error: nil, status: :created)
    end

    # Puts the invitee on the roster immediately, in the same `invited` state
    # a CSV import leaves them in, so staff can see them and the "Incomplete
    # Onboarding" message audience can reach them before they ever sign in.
    #
    # `invited` specifically, never `in_progress`: ParticipantEvent#onboarding_held?
    # keys off that status, and it is what keeps the wizard shut for someone
    # whose invitation is still held by the event.
    #
    # Always a new participant holding only what was sent here, even when
    # Attend already knows the address: what the person gave other events isn't
    # this event's to see or change. Opening onboarding moves the registration
    # onto their own record (see Participant#take_over_registration!).
    def register_invitee(attributes)
      participant = Participant.create!(
        email: @email,
        # Legal names are validated on every save, but an invitation may
        # only carry an address. The onboarding OIDC backfill looks for the
        # placeholder, so the real name lands on first sign-in.
        legal_first_name: @first_name.presence || Participant::NAME_PLACEHOLDER,
        legal_last_name: @last_name.presence || Participant::NAME_PLACEHOLDER,
        **attributes
      )

      # The birthday is kept even if it ages them out; onboarding holds them
      # until staff sort it out (see ParticipantEvent#skip_age_check).
      ParticipantEvent.create!(participant: participant, event: @event, status: :invited, skip_age_check: true)
    end

    # Returns [attributes, error].
    def invitee_details
      attributes = {}
      attributes[:preferred_name] = @details[:preferred_name].to_s.strip if @details[:preferred_name].present?
      if @details[:date_of_birth].present?
        date_of_birth = Date.iso8601(@details[:date_of_birth].to_s)
        return [ nil, "date_of_birth can't be in the future" ] if date_of_birth > Date.current

        attributes[:date_of_birth] = date_of_birth
      end
      attributes[:phone] = @details[:phone].to_s.strip if @details[:phone].present?
      Participant::ADDRESS_FIELDS.each do |field|
        attributes[field] = @details[field].to_s.strip if @details[field].present?
      end

      if @details[:country].present?
        country = CountryCodes.normalize(@details[:country])
        return [ nil, CountryCodes.unknown_message(@details[:country]) ] unless country

        attributes[:country_of_residence] = country
      end

      [ attributes, nil ]
    rescue Date::Error
      [ nil, "date_of_birth must be a date in YYYY-MM-DD format" ]
    end
  end
end
