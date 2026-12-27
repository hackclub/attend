module Api
  module V1
    class ParticipantsController < BaseController
      include Pundit::Authorization
      include Api::V1::ApiAuditing

      requires_scope "support:read", only: :lookup

      before_action :restrict_api_key_actions
      before_action :set_event
      before_action :set_participant_event, only: [ :show, :update, :destroy ]

      def index
        sync_cutoff = Time.current
        participant_events = @event.participant_events
          .includes(
            :event,
            :medical,
            :dietary,
            :safeguarding_info,
            :consents,
            participant: { headshot_attachment: :blob },
            guardian_participant_events: [ :guardian, :emergency_contacts ],
            travel_inbound: :travel_legs,
            travel_outbound: :travel_legs,
            scans: :scan_context
          )
          .where("participant_events.updated_at <= ?", sync_cutoff)

        if params[:updated_since].present?
          since = Time.zone.parse(params[:updated_since])
          participant_events = participant_events.where("participant_events.updated_at > ?", since)
        end

        participant_events = participant_events.to_a
        preload_invitations_for(participant_events)

        render json: {
          participants: participant_events.map { |pe| participant_json(pe) },
          synced_at: sync_cutoff.iso8601(6)
        }
      end

      def show
        render json: {
          participant: participant_json(@participant_event, detailed: true)
        }
      end

      def search
        query = params[:q].to_s.strip
        return render json: { results: [] } if query.blank?

        # A scanned or pasted participant id finds them too.
        by_id = Participant.where("CAST(participants.id AS TEXT) LIKE ?", "%#{ActiveRecord::Base.sanitize_sql_like(query.downcase)}%")
        participant_events = @event.participant_events
          .joins(:participant)
          .merge(Participant.trigram_search(query).or(by_id))
          .preload(:participant, :medical, :dietary, :safeguarding_info, scans: :scan_context)
          .order(Arel.sql("#{Participant.trigram_search_rank_sql(query)} DESC"))
          .limit(20)
          .to_a
        preload_invitations_for(participant_events)

        render json: {
          results: participant_events.map { |pe| participant_json(pe) }
        }
      end

      def create
        # API keys are event-scoped credentials issued by an event admin, so
        # they may invite. A signed-in person needs the event admin role;
        # api_participants? alone (checked in set_event) lets ops, limited, and
        # safeguarding leads read the roster, not add to it.
        authorize @event, :invite_participants? unless api_key_request?

        email = params[:email]&.strip&.downcase
        first_name = params[:first_name]&.strip
        last_name = params[:last_name]&.strip
        name = [ first_name, last_name ].compact.join(" ").presence

        details, details_error = invitee_details
        if details_error
          return render json: { success: false, error: details_error }, status: :unprocessable_entity
        end

        if email.blank?
          return render json: { success: false, error: "Email is required" }, status: :unprocessable_entity
        end

        unless email.match?(URI::MailTo::EMAIL_REGEXP)
          return render json: { success: false, error: "Invalid email format" }, status: :unprocessable_entity
        end

        if Ban.banned?(email)
          return render json: { success: false, error: "This email is banned from events" }, status: :unprocessable_entity
        end

        existing_invitation = @event.invitations.for_email(email).first
        if existing_invitation
          error = existing_invitation.held? ? "This email has already been added; its invitation is held" : "An invitation has already been sent to this email"
          return render json: { success: false, error: error }, status: :conflict
        end

        # LOWER() so an attendee stored in another case is still already
        # registered.
        if @event.participants.where("LOWER(participants.email) = ?", email).exists?
          return render json: { success: false, error: "This email is already registered for this event" }, status: :conflict
        end

        begin
          invitation = nil
          participant_event = nil

          # One unit: an invitation nobody is on the roster for, or a roster
          # entry nobody was invited to, are both worse than neither.
          ActiveRecord::Base.transaction do
            invitation = Invitation.issue!(event: @event, email: email, name: name, send: false)
            participant_event = register_invitee(email: email, first_name: first_name, last_name: last_name, details: details)
          end

          # Only once both rows are committed. The mail job is enqueued
          # immediately rather than on commit, and the mailer find-or-creates
          # the invitation, so sending from inside the transaction would
          # resurrect and email an invitation the rollback had just undone.
          # Honours the event's hold: while onboarding invitations are held,
          # the invitation is recorded and goes out when they're released.
          #
          # `send_invitation: false` is for an event with its own registration
          # site: the person is on the roster and can register there, and
          # Attend doesn't email them a link to its own form. The invitation
          # stays unsent, so releasing held invitations later still emails it.
          silent = params.key?(:send_invitation) && !ActiveModel::Type::Boolean.new.cast(params[:send_invitation])
          invitation.deliver_later unless silent

          held = @event.onboarding_invites_held?
          message = if silent then "Added #{email} without an invitation email"
          elsif held then "Invitation held for #{email}"
          else "Invitation sent to #{email}"
          end

          render json: {
            success: true,
            held: held,
            invitation_sent: !silent && !held,
            message: message,
            event: @event.name,
            participant_id: participant_event.participant_id,
            participant_event_id: participant_event.id,
            status: participant_event.status,
            # Same gate as #participant_json: see #invite_url_for. nil while held.
            **(include_pii? ? { invite_url: invitation_url_unless_held(invitation) } : {})
          }, status: :created
        rescue ActiveRecord::RecordInvalid => e
          render json: { success: false, error: e.record.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end
      end

      # Read-only participation check. Unlike `create`, this never sends an
      # invitation or mutates anything, so it is safe to call on every sign-in.
      # Takes `email` or `slack_id`, never both: the response echoes the key it
      # matched on, and echoing one that wasn't checked would read as a match.
      # `participant_event_id` is the id the admin participant page and #show
      # are keyed on.
      #
      # Email works for every caller that can reach the event. Slack ID is for
      # the support bot only (see #slack_lookup_allowed?).
      def lookup
        email = params[:email].to_s.strip.downcase
        slack_id = params[:slack_id].to_s.strip.upcase

        if email.blank? && slack_id.blank?
          return render json: { error: "Email or slack_id is required" }, status: :unprocessable_entity
        end

        if email.present? && slack_id.present?
          return render json: { error: "Send email or slack_id, not both" }, status: :unprocessable_entity
        end

        if slack_id.present? && !slack_lookup_allowed?
          return render json: {
            error: "Looking up by slack_id needs a global API token with the support:read scope"
          }, status: :forbidden
        end

        participant_event = if email.present?
          participant = @event.participants.where(email: email).order(:created_at).first
          participant && @event.participant_events.find_by(participant_id: participant.id)
        else
          matches = participant_events_for_slack_id(slack_id).limit(2).to_a
          if matches.size > 1
            return render json: { error: "More than one registration matches that Slack ID" }, status: :conflict
          end
          matches.first
        end

        render json: {
          email: email.presence,
          slack_id: slack_id.presence,
          registered: participant_event.present?,
          participant_id: participant_event&.participant_id,
          participant_event_id: participant_event&.id,
          admin_url: participant_event && AttendUrls.registration_url(participant_event),
          status: participant_event&.status
        }
      end

      # Edits the person (name, contact details, sizing) and, with `status`,
      # where their registration stands. Sending status=withdrawn is the
      # withdraw button; status=in_progress is the reinstate button, after
      # which the status lands wherever their requirements put it. Nothing
      # else can be set: see ParticipantEvent::STAFF_SETTABLE_STATUSES.
      def update
        authorize @participant_event, :update? unless api_key_request?

        status = params[:status].presence
        if status && !ParticipantEvent::STAFF_SETTABLE_STATUSES.include?(status.to_s)
          return render_error(
            "#{status} can't be set. A registration's status follows what it still needs, so the only ones " \
            "to send are withdrawn, rejected, and in_progress (which undoes either)."
          )
        end

        participant = @participant_event.participant
        attributes = participant_update_params

        if attributes.empty? && status.nil?
          return render_error("Nothing to update. Send a `participant` object and/or a `status`.")
        end

        # update? also admits the participant themselves, who can't change
        # their own status; moving into or out of rejected is held to event
        # admins. Event and series
        # API keys are issued by event admins and can already create and
        # delete registrations outright, so they keep this.
        if status && !api_key_request? && !policy(@participant_event).change_status?(status)
          return render json: {
            error: "Only event staff can change a registration's status, and only event admins can reject one or undo a rejection."
          }, status: :forbidden
        end

        if attributes[:country_of_residence].present?
          country = CountryCodes.normalize(attributes[:country_of_residence])
          return render_error(unknown_country_error(attributes[:country_of_residence])) unless country

          attributes[:country_of_residence] = country
        end

        # Cast the way the column will, so whatever would be stored is what's checked.
        date_of_birth = ActiveModel::Type::Date.new.cast(attributes[:date_of_birth])
        return render_error("date_of_birth can't be in the future") if date_of_birth && date_of_birth > Date.current

        # Backfills send fill_blanks so they only add what's missing and
        # never overwrite something the participant entered themselves.
        fill_blanks = ActiveModel::Type::Boolean.new.cast(params[:fill_blanks])
        if fill_blanks
          sent_fields = attributes.keys
          attributes = participant.blank_attributes_only(attributes)
          skipped_fields = sent_fields - attributes.keys
        end

        if attributes[:email].present? && (refusal = participant_email_guard.refusal(participant, attributes[:email]))
          return render_error("Email #{refusal}")
        end

        participant.assign_attributes(attributes)
        if (refused = participant_email_guard.refused_identity_fields(participant)).any?
          return render_error("#{refused.to_sentence} #{participant_email_guard.identity_refusal(participant)}")
        end

        ActiveRecord::Base.transaction do
          participant.save! if attributes.any?
          @participant_event.set_by_staff!(status, metadata: { via: "api" }) if status
        end

        audit_api_change!(:record_update, participant) if attributes.any?
        audit_api_change!(status_audit_action(status), @participant_event, metadata: { status: status }) if status

        response = { participant: participant_json(@participant_event.reload) }
        response[:skipped_fields] = skipped_fields if fill_blanks
        render json: response
      rescue ActiveRecord::RecordInvalid => e
        render_error(e.record.errors.full_messages.to_sentence)
      end

      # Removes this person's registration for this event — their profile,
      # travel, consents and scans for it — and nothing else. The Participant
      # row survives, along with their registrations for other events, so
      # someone deleted from one event is not deleted from Attend.
      def destroy
        authorize @participant_event, :destroy? unless api_key_request?

        name = @participant_event.participant.display_name
        revoked = nil
        ActiveRecord::Base.transaction do
          revoked = @participant_event.revoke_invitations!.size
          @participant_event.destroy!
        end
        audit_api_change!(:record_destroy, @participant_event, changed_fields: {},
          metadata: { participant_name: name, invitations_revoked: revoked })

        head :no_content
      end

      # Minimal roster for external integrations: just enough to build an
      # allowlist (email and name), excluding withdrawn/rejected registrations.
      # Unlike `index`, this exposes none of the sensitive
      # medical/safeguarding/travel data, so event API keys may call it.
      def roster
        participant_events = @event.participant_events
          .where.not(status: [ :withdrawn, :rejected ])
          .includes(:participant, scans: :scan_context)

        render json: {
          participants: participant_events.map { |pe|
            participant = pe.participant
            {
              # The registration id the invite returned, so a caller can match
              # entries to its own records even after the person changes their
              # email here.
              participant_event_id: pe.id,
              email: participant.email,
              # Mirror Participant#display_name: preferred name wins when set.
              first_name: participant.preferred_name.presence || participant.legal_first_name,
              last_name: participant.legal_last_name,
              slack_user_id: participant.slack_user_id,
              status: pe.status,
              # When they were first scanned in at a check-in point, so an
              # integration can tell who actually showed up. A time, not PII.
              checked_in_at: pe.check_in_time&.iso8601
            }
          },
          synced_at: Time.current.iso8601
        }
      end

      private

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
      def register_invitee(email:, first_name:, last_name:, details: {})
        participant = Participant.create!(
          email: email,
          # Legal names are validated on every save, but an invitation may
          # only carry an address. The onboarding OIDC backfill looks for the
          # placeholder, so the real name lands on first sign-in.
          legal_first_name: first_name.presence || Participant::NAME_PLACEHOLDER,
          legal_last_name: last_name.presence || Participant::NAME_PLACEHOLDER,
          **details
        )

        # The birthday is kept even if it ages them out; onboarding holds them
        # until staff sort it out (see ParticipantEvent#skip_age_check).
        ParticipantEvent.create!(participant: participant, event: @event, status: :invited, skip_age_check: true)
      end

      # Optional details an integration can send with an invitation, so the
      # participant's record starts filled in. Returns [attributes, error].
      def invitee_details
        details = {}
        details[:preferred_name] = params[:preferred_name].to_s.strip if params[:preferred_name].present?
        if params[:date_of_birth].present?
          date_of_birth = Date.iso8601(params[:date_of_birth].to_s)
          return [ nil, "date_of_birth can't be in the future" ] if date_of_birth > Date.current

          details[:date_of_birth] = date_of_birth
        end
        details[:phone] = params[:phone].to_s.strip if params[:phone].present?
        Participant::ADDRESS_FIELDS.each do |field|
          details[field] = params[field].to_s.strip if params[field].present?
        end

        if params[:country].present?
          country = CountryCodes.normalize(params[:country])
          return [ nil, unknown_country_error(params[:country]) ] unless country

          details[:country_of_residence] = country
        end

        [ details, nil ]
      rescue Date::Error
        [ nil, "date_of_birth must be a date in YYYY-MM-DD format" ]
      end

      def unknown_country_error(value)
        "#{value.to_s.inspect} isn't a country Attend knows. Send an ISO 3166-1 alpha-2 code (e.g. US) or the country's English name."
      end

      # An API key may send invitations, read minimal identity/registration
      # data (lookup, roster), and manage a registration (update, destroy) —
      # never the full participant payload from index/show, which includes
      # sensitive medical/safeguarding/travel PII. Applies to event and series
      # keys alike: a series key is broader in reach, not in what it may read.
      #
      # update is on this list even though it *writes* fields a key can't read
      # back: an integration that owns the source of truth for someone's name,
      # phone number or address should be able to correct Attend, and the
      # response is redacted for keys exactly as index/show would be (see
      # include_pii?).
      API_KEY_ALLOWED_ACTIONS = %w[create lookup roster update destroy].freeze

      def restrict_api_key_actions
        return unless api_key_request?
        return if API_KEY_ALLOWED_ACTIONS.include?(action_name)

        render json: { error: "API key is not authorized for this action" }, status: :forbidden
      end

      # Mirrors Admin::ParticipantsController#participant_params, minus the
      # headshot (a file upload has no place in a JSON API). Only the keys
      # actually sent are written, so a one-field PATCH stays a one-field PATCH.
      #
      # Date of birth, phone, country and address are left out for signed-in
      # people in a PII-restricted role (see participant_update_params). API
      # keys can write them though they cannot read them back — an integration
      # correcting a record it owns doesn't need to see what was there before.
      PARTICIPANT_WRITABLE_FIELDS = %i[
        legal_first_name legal_last_name preferred_name email
        date_of_birth phone pronouns tshirt_size country_of_residence
        address_line_1 address_line_2 city state postal_code
      ].freeze

      # Resolving a Slack ID to a registration is a support-bot capability, not
      # part of what an event or series key (or a signed-in person on the
      # mobile app) is for. Matches how Api::V1::UsersController gates its
      # Slack lookup: a global token that permits support:read, which includes
      # an unrestricted one.
      def slack_lookup_allowed?
        current_token.is_a?(GlobalApiToken) && current_token.permits?("support:read")
      end

      # Only the Slack ID Hack Club Auth verified for the participant's account
      # counts. The participant and registration columns are typed by people,
      # and anyone can type someone else's ID there, so a registration nobody
      # has signed in to can't be found this way.
      def participant_events_for_slack_id(slack_id)
        @event.participant_events.joins(participant: :user).where(users: { verified_slack_id: slack_id })
      end

      def participant_email_guard
        return ParticipantEmailGuard.for_user(current_user) unless api_key_request?

        ParticipantEmailGuard.for_api_key(
          current_series_from_api_key ? current_series_from_api_key.events : Event.where(id: current_event_from_api_key)
        )
      end

      def participant_update_params
        return {} if params[:participant].blank?

        permitted = PARTICIPANT_WRITABLE_FIELDS
        # As on the web and in MCP, a role that can't read these can't write
        # them either. Dropped before anything else looks at them, so
        # fill_blanks can't tell the caller which of them are on file.
        unless api_key_request? || include_pii?
          permitted -= SensitiveFields.restricted_names(Participant).map(&:to_sym)
        end

        params.require(:participant).permit(*permitted).to_h.symbolize_keys
      end

      # The web has dedicated withdraw/unwithdraw buttons that audit under
      # their own action names; a status change through the API is the same
      # event and should read the same way in the audit log.
      def status_audit_action(status)
        case status.to_s
        when "withdrawn" then :withdraw
        when "in_progress" then :unwithdraw
        else :record_update
        end
      end

      def set_event
        @event = Event.find_by(id: params[:event_id]) || Event.find_by!(slug: params[:event_id])
        Current.event = @event

        if api_key_request?
          require_api_key_event_scope!(@event)
        else
          authorize @event, :api_participants?
        end
      end

      def set_participant_event
        @participant_event = @event.participant_events
          .includes(
            :participant,
            :event,
            :medical,
            :dietary,
            :accessibility,
            :accommodation,
            :safeguarding_info,
            :consents,
            guardian_participant_events: [ :guardian, :emergency_contacts ],
            travel_inbound: :travel_legs,
            travel_outbound: :travel_legs,
            scans: :scan_context
          )
          .find(params[:id])
      end

      def participant_json(pe, detailed: false)
        participant = pe.participant
        medical = pe.medical
        dietary = pe.dietary
        safeguarding = pe.safeguarding_info

        data = {
          participant_id: participant.id,
          participant_event_id: pe.id,
          display_name: participant.display_name,
          full_name: participant.full_name,
          email: participant.email,
          # The phone is omitted, not nulled, for PII-restricted roles — same
          # contract as date_of_birth and address in #personal_json.
          **pii_gated(Participant, phone: participant.phone),
          slack_user_id: participant.slack_user_id,
          pronouns: participant.pronouns,
          headshot_url: headshot_url_for(participant),
          status: pe.status,
          checked_in_at: pe.check_in_time&.iso8601,
          nfc_badge_token: pe.event.nfc_badges_enabled? ? pe.nfc_badge_token : nil,
          nfc_badge_assigned: pe.nfc_badge_assigned?,

          has_anaphylaxis_risk: medical&.has_anaphylaxis_risk || false,
          requires_refrigeration: medical&.requires_refrigeration || false,
          cross_contamination_risk: dietary&.cross_contamination_risk || false,
          **safeguarding_flags_json(safeguarding),

          waiver_signed: pe.waiver_signed?,
          updated_at: pe.updated_at.iso8601
        }

        if can_view_sensitive_data?
          data.merge!(
            allergies: medical&.allergies,
            medical_conditions: medical&.medical_conditions,
            medications: medical&.medications,
            diet_type: dietary&.diet_type,
            life_threatening_allergies: dietary&.life_threatening_allergies,
            freedom_waiver_granted: safeguarding&.freedom_waiver_granted || false,
            emergency_contacts: emergency_contacts_json(pe)
          )

          # Add primary guardian contact info
          primary_guardian = pe.guardian_participant_events.first&.guardian
          if primary_guardian
            data.merge!(
              parent_guardian_name: primary_guardian.full_name,
              parent_guardian_phone: primary_guardian.phone,
              parent_guardian_email: primary_guardian.email
            )
          end
        end

        data[:travel_inbound] = travel_json(pe.travel_inbound) if pe.travel_inbound
        data[:travel_outbound] = travel_json(pe.travel_outbound) if pe.travel_outbound

        data[:scans_by_context] = scans_by_context_json(pe)

        data[:invite_url] = invite_url_for(participant) if include_pii?

        if detailed
          data.merge!(detailed_participant_fields(pe))
        end

        data
      end

      # Left out, not sent as false, for callers who can't see safeguarding
      # records, so a client can tell "not permitted" from "not flagged".
      def safeguarding_flags_json(safeguarding)
        return {} unless can_view_safeguarding_flags?

        {
          high_support_flag: safeguarding&.high_support_flag || false,
          can_leave_unaccompanied: safeguarding&.can_leave_unaccompanied || false
        }
      end

      # Memoized for the same reason as can_view_sensitive_data? below.
      def can_view_safeguarding_flags?
        return @can_view_safeguarding_flags if defined?(@can_view_safeguarding_flags)

        @can_view_safeguarding_flags = current_user.present? && policy(@event).view_safeguarding?
      end

      def detailed_participant_fields(pe)
        participant = pe.participant
        medical = pe.medical
        dietary = pe.dietary
        accessibility = pe.accessibility
        accommodation = pe.accommodation
        safeguarding = pe.safeguarding_info

        extra = {
          personal: personal_json(participant),
          accommodation: accommodation_json(accommodation),
          consents: pe.consents.map { |c| consent_json(c) },
          guardians: pe.guardian_participant_events.map { |gpe| guardian_json(gpe) }
        }

        if can_view_sensitive_data?
          extra[:medical_detail] = medical_detail_json(medical)
          extra[:dietary_detail] = dietary_detail_json(dietary)
          extra[:accessibility] = accessibility_json(accessibility)
          extra[:safeguarding_detail] = safeguarding_detail_json(safeguarding)
        end

        extra
      end

      # `age` is always present; `date_of_birth` and `address` are omitted
      # entirely for PII-restricted roles rather than sent as null, so a client
      # can tell "not permitted" from "not on file".
      def personal_json(participant)
        base = {
          legal_first_name: participant.legal_first_name,
          legal_last_name: participant.legal_last_name,
          preferred_name: participant.preferred_name,
          age: participant.date_of_birth ? age_from(participant.date_of_birth) : nil,
          tshirt_size: participant.tshirt_size,
          engagement_preference: participant.engagement_preference,
          engagement_notes: participant.engagement_notes
        }
        address = pii_gated(Participant,
          address_line_1: participant.address_line_1,
          address_line_2: participant.address_line_2,
          city: participant.city,
          state: participant.state,
          postal_code: participant.postal_code,
          country_of_residence: participant.country_of_residence)
        return base if address.empty?

        base.merge(
          **pii_gated(Participant, date_of_birth: participant.date_of_birth&.iso8601),
          address: {
            line_1: address[:address_line_1],
            line_2: address[:address_line_2],
            city: address[:city],
            state: address[:state],
            postal_code: address[:postal_code],
            country: address[:country_of_residence]
          }.compact_blank
        )
      end

      def age_from(dob)
        today = Date.current
        age = today.year - dob.year
        age -= 1 if today < dob + age.years
        age
      end

      def accommodation_json(acc)
        return nil unless acc
        {
          check_in_date: acc.check_in_date&.iso8601,
          check_out_date: acc.check_out_date&.iso8601,
          gender_identity: acc.gender_identity,
          gender_identity_other: acc.gender_identity_other,
          assigned_room: acc.assigned_room,
          rooming_exempt: acc.rooming_exempt,
          venue_name: acc.venue_name,
          preferred_roommate_genders: acc.preferred_roommate_genders,
          roommate_preferences: acc.roommate_preferences,
          roommate_exclusions: acc.roommate_exclusions,
          quiet_room_preference: acc.quiet_room_preference,
          room_type_preference: acc.room_type_preference,
          accessibility_needs: acc.accessibility_needs,
          notes: acc.notes
        }
      end

      def medical_detail_json(med)
        return nil unless med
        {
          allergy_severity: med.allergy_severity,
          emergency_action_plan: med.emergency_action_plan,
          additional_notes: med.additional_notes
        }
      end

      def dietary_detail_json(diet)
        return nil unless diet
        {
          intolerances: diet.intolerances,
          notes: diet.notes
        }
      end

      def accessibility_json(acc)
        return nil unless acc
        {
          mobility_needs: acc.mobility_needs,
          uses_wheelchair: acc.uses_wheelchair,
          step_free_required: acc.step_free_required,
          sensory_needs: acc.sensory_needs,
          light_sensitivity: acc.light_sensitivity,
          noise_sensitivity: acc.noise_sensitivity,
          strobe_sensitivity: acc.strobe_sensitivity,
          communication_needs: acc.communication_needs,
          needs_captioning: acc.needs_captioning,
          needs_large_print: acc.needs_large_print,
          needs_sign_language: acc.needs_sign_language,
          neurodivergent_notes: acc.neurodivergent_notes,
          has_adhd: acc.has_adhd,
          has_autism: acc.has_autism,
          has_dyslexia: acc.has_dyslexia,
          religious_practices: acc.religious_practices,
          prayer_space_required: acc.prayer_space_required,
          requires_private_space: acc.requires_private_space,
          distance_limitations: acc.distance_limitations,
          unavailable_times: acc.unavailable_times,
          other_needs: acc.other_needs
        }
      end

      def safeguarding_detail_json(sg)
        return nil unless sg
        {
          high_support_notes: sg.high_support_notes,
          authorized_pickup_adults: sg.authorized_pickup_adults,
          other_instructions: sg.other_instructions
        }
      end

      def consent_json(consent)
        {
          id: consent.id,
          consent_type: consent.consent_type,
          status: consent.status,
          pending_on: consent.pending_on,
          sent_at: consent.sent_at&.iso8601,
          viewed_at: consent.respond_to?(:viewed_at) ? consent.viewed_at&.iso8601 : nil,
          participant_signed_at: consent.participant_signed_at&.iso8601,
          guardian_signed_at: consent.guardian_signed_at&.iso8601,
          signed_at: consent.signed_at&.iso8601,
          **pii_gated(Consent, document_url: consent.document_url, documents: consent.signed_documents),
          failure_reason: consent.failure_reason
        }
      end

      def guardian_json(gpe)
        g = gpe.guardian
        {
          id: gpe.id,
          guardian_id: g&.id,
          name: g&.full_name,
          **pii_gated(Guardian, email: g&.email, phone: gpe.phone_override.presence || g&.phone),
          relationship: gpe.relationship,
          is_primary: gpe.is_primary_guardian,
          status: gpe.status,
          accepted_at: gpe.accepted_at&.iso8601,
          completed_at: gpe.completed_at&.iso8601,
          **pii_gated(GuardianParticipantEvent, invited_via_email: gpe.invited_via_email),
          invite_token_sent_at: gpe.invite_token_sent_at&.iso8601,
          media_permission: gpe.media_permission,
          photo_permission: gpe.photo_permission,
          travel_permission: gpe.travel_permission,
          emergency_medical_consent: gpe.emergency_medical_consent,
          otc_medication_consent: gpe.otc_medication_consent,
          emergency_contacts: gpe.emergency_contacts.by_priority.map { |ec| emergency_contact_json(ec) }
        }
      end

      # An emergency contact's phone number is the one number a PII-restricted
      # role keeps — you can't run an incident without being able to call
      # someone — but they get the first name only, and no email address.
      def emergency_contact_json(ec)
        full = pii_gated(EmergencyContact, name: ec.name, email: ec.email, relationship: ec.relationship)

        {
          id: ec.id,
          name: full.fetch(:name) { ec.first_name },
          phone: ec.phone,
          **full.slice(:email, :relationship),
          priority: ec.priority
        }
      end

      def scans_by_context_json(pe)
        scans = pe.scans.sort_by(&:scanned_at)
        scans.group_by(&:scan_context).map do |context, context_scans|
          next unless context
          {
            scan_context_id: context.id,
            scan_context_name: context.name,
            checks_in: context.checks_in,
            is_travel_pickup: context.is_travel_pickup,
            is_airport: context.is_travel_pickup,
            scan_count: context_scans.size,
            first_scanned_at: context_scans.first&.scanned_at&.iso8601,
            last_scanned_at: context_scans.last&.scanned_at&.iso8601
          }
        end.compact
      end

      def travel_json(travel)
        return nil unless travel

        {
          id: travel.id,
          direction: travel.direction,
          mode: travel.mode,
          visa_required: travel.visa_required,
          visa_status: travel.visa_status,
          visa_type: travel.visa_type,
          visa_number: travel.visa_number,
          passport_nationality: travel.passport_nationality,
          is_unaccompanied_minor: travel.is_unaccompanied_minor || false,
          carrier: travel.carrier,
          flight_number: travel.flight_number,
          train_departure_station: travel.train_departure_station,
          train_arrival_station: travel.train_arrival_station,
          departure_station: travel.departure_station,
          arrival_station: travel.arrival_station,
          departure_city: travel.departure_city,
          arrival_city: travel.arrival_city,
          departure_time: travel.departure_time&.iso8601,
          arrival_time: travel.arrival_time&.iso8601,
          expected_arrival_time: travel.expected_arrival_time&.iso8601,
          bus_departure_location: travel.bus_departure_location,
          bus_arrival_location: travel.bus_arrival_location,
          **pii_gated(Travel, origin_address: travel.origin_address),
          other_details: travel.other_details,
          notes: travel.notes,
          pickup_dismissed_at: travel.pickup_dismissed_at&.iso8601,
          legs: travel.travel_legs.map { |leg| travel_leg_json(leg) }
        }
      end

      def travel_leg_json(leg)
        {
          id: leg.id,
          position: leg.position,
          flight_code: leg.flight_code,
          departure_airport: leg.departure_airport,
          arrival_airport: leg.arrival_airport,
          departure_time: leg.departure_time&.iso8601,
          arrival_time: leg.arrival_time&.iso8601,
          live_status: leg.live_status,
          live_departure_time: leg.live_departure_time&.iso8601,
          live_arrival_time: leg.live_arrival_time&.iso8601,
          travel_picked_up_at: leg.travel_picked_up_at&.iso8601,
          airport_picked_up_at: leg.travel_picked_up_at&.iso8601
        }
      end

      # Whether this caller gets exact dates of birth, addresses, phone numbers,
      # and the people around a participant (guardian and emergency contact
      # details). A participant's own email address is not gated. Memoized
      # for the same reason as can_view_sensitive_data? below. An API key
      # never gets any of it: it may write these fields through #update, but
      # what comes back is the same redacted shape a PII-restricted role sees.
      def include_pii?
        return @include_pii if defined?(@include_pii)

        @include_pii =
          if api_key_request?
            false
          else
            current_user.nil? || current_user.can_view_participant_pii?(@event)
          end
      end

      # The fields of `model` in `attributes` that this caller may see: all of
      # them, or for a PII-restricted role and for API keys, only those the
      # SensitiveFields registry doesn't mark as restricted PII. Hidden fields
      # are left out rather than nulled, so a client can tell "not permitted"
      # from "not on file".
      def pii_gated(model, **attributes)
        SensitiveFields.visible(model, attributes, pii: include_pii?)
      end

      # Memoized per request: participant_json calls this once per participant,
      # and safeguarding_lead_for? is an EXISTS query. `defined?` guard because
      # the memoized value is usually false.
      def can_view_sensitive_data?
        return @can_view_sensitive_data if defined?(@can_view_sensitive_data)

        @can_view_sensitive_data =
          if current_user
            current_user.global_admin? || current_user.safeguarding_lead_for?(@event)
          else
            false
          end
      end

      def emergency_contacts_json(pe)
        pe.guardian_participant_events.flat_map do |gpe|
          gpe.emergency_contacts.sort_by { |ec| ec.priority || Float::INFINITY }.map do |ec|
            full = pii_gated(EmergencyContact, name: ec.name, relationship: ec.relationship)

            {
              name: full.fetch(:name) { ec.first_name },
              phone: ec.phone,
              **full.slice(:relationship),
              priority: ec.priority
            }
          end
        end
      end

      # The person's own onboarding link, from their newest invitation to this
      # event that matches their current email: someone invited more than once
      # has only one open invitation at a time, and it is always the newest.
      # nil when no invitation matches (they registered without one, it was
      # revoked, or their email has changed since), and while it is held.
      #
      # Only for callers who pass #include_pii?: it is this person's private
      # link, not something a roster needs to hand around.
      def invite_url_for(participant)
        email = participant.email.to_s.downcase
        invitation =
          if @invitations_by_email
            @invitations_by_email[email]
          else
            @event.invitations.for_email(email).order(:created_at).last
          end

        invitation_url_unless_held(invitation)
      end

      # For list responses: one query for the invitations of just the people
      # being serialized, instead of one per person. A no-op for callers who
      # don't get the link. Loaded through @event.invitations so each record's
      # `event` is @event itself (the inverse of has_many :invitations), which
      # keeps Invitation#withheld? from querying the event once per row.
      def preload_invitations_for(participant_events)
        return unless include_pii?

        emails = participant_events.map { |pe| pe.participant.email.to_s.downcase }.uniq
        @invitations_by_email = @event.invitations
          .where("LOWER(invitations.email) IN (?)", emails.presence || [ "" ])
          .select(:id, :event_id, :email, :token, :sent_at, :accepted_at, :created_at)
          .order(:created_at)
          .index_by { |invitation| invitation.email.downcase }
      end

      # While the event holds onboarding invitations, an unsent invitation's
      # link stays private: the person hasn't been told about the event yet.
      # Invitation#withheld?, not #held?, because #create answers before the
      # mail job stamps sent_at.
      def invitation_url_unless_held(invitation)
        return if invitation.nil?
        return if invitation.withheld?

        AttendUrls.invitation_url(invitation)
      end

      def default_url_host
        ENV.fetch("APP_HOST") { Rails.application.config.action_mailer.default_url_options[:host] || "localhost:3000" }
      end

      def headshot_url_for(participant)
        return nil unless participant.headshot.attached?

        host = request.host_with_port
        protocol = request.protocol
        path = Rails.application.routes.url_helpers.rails_storage_proxy_path(participant.headshot, only_path: true, expires_at: headshot_url_expiry)
        "#{protocol}#{host}#{path}"
      rescue StandardError => e
        Rails.logger.error("Failed to generate headshot URL: #{e.message}")
        nil
      end
    end
  end
end
