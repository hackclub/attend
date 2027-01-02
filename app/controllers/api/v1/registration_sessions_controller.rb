module Api
  module V1
    # Where an event's own registration site trades a participant's Hack Club
    # Auth sign-in for a token that reaches that participant's registration.
    #
    # Two things have to be presented together:
    #
    #   * the event's (or its series') API key, which says the request comes
    #     from the event's own server, and
    #   * a Hack Club Auth access token the participant was just issued by
    #     signing in on that site, which says who they are.
    #
    # Neither is enough alone. An access token from some other Hack Club app
    # gets nowhere without an event's key, and a key can't open a
    # registration for someone who hasn't signed in on the site holding it.
    # The token that comes back reaches this one registration and nothing
    # else, so it can go to the participant's browser.
    class RegistrationSessionsController < BaseController
      include Api::V1::ApiAuditing
      include Api::V1::RefusesBannedUsers

      before_action :require_api_key
      before_action :set_event

      def create
        identity = HackClubAuth::Identity.fetch(params[:hack_club_access_token])
        unless identity
          return render json: {
            error: "Hack Club Auth didn't accept that access token", code: "hack_club_token_invalid"
          }, status: :unauthorized
        end
        if identity.email.blank?
          return render json: {
            error: "The access token doesn't show the person's email. Ask for the email scope when signing them in.",
            code: "hack_club_email_missing"
          }, status: :unprocessable_entity
        end

        user = identity.find_or_create_user!
        return render json: { error: BANNED_MESSAGE, code: "banned" }, status: :forbidden if banned_from_app?(user)

        register = ActiveModel::Type::Boolean.new.cast(params[:register]) || false
        outcome = RegistrationForm::Entry.new(
          user: user, event: @event, verified_email: identity.email, register: register
        ).call
        unless outcome.ok?
          return render json: { error: outcome.message, code: outcome.refusal.to_s }, status: refusal_status(outcome.refusal)
        end

        registration = outcome.participant_event
        fill_in_name(registration.participant, identity)

        token = RegistrationToken.generate_for(
          registration, user: user, issued_by: current_event_api_token || current_series_api_token
        )
        audit_api_change!(:record_create, token, changed_fields: {},
          metadata: { participant_event_id: registration.id, registered: register })

        render json: {
          token: token.token,
          expires_at: token.expires_at.iso8601,
          registration: RegistrationForm::Serializer.new(registration).overview
        }, status: :created
      rescue User::HackClubAccountMismatch
        render json: {
          error: "That email belongs to an Attend account another Hack Club account signs in to",
          code: "account_mismatch"
        }, status: :conflict
      rescue HackClubAuth::Identity::Unavailable
        render json: { error: "Hack Club Auth couldn't be reached. Try again shortly.", code: "hack_club_auth_unavailable" },
          status: :service_unavailable
      end

      private

      # A person holding a mobile or global token is already signed in to
      # Attend; this exchange is for a site's server.
      def require_api_key
        return if api_key_request?

        render json: { error: "This endpoint takes an event or series API key" }, status: :forbidden
      end

      def set_event
        @event = Event.find_by(id: params[:event_id]) || Event.find_by!(slug: params[:event_id])
        Current.event = @event
        require_api_key_event_scope!(@event)
      end

      def refusal_status(refusal)
        case refusal
        when :not_invited then :not_found
        when :invalid then :unprocessable_entity
        else :forbidden
        end
      end

      # A new record starts with a placeholder name; Hack Club Auth usually
      # knows a better one.
      def fill_in_name(participant, identity)
        updates = {}
        updates[:legal_first_name] = identity.first_name if identity.first_name && Participant.name_placeholder?(participant.legal_first_name)
        updates[:legal_last_name] = identity.last_name if identity.last_name && Participant.name_placeholder?(participant.legal_last_name)
        participant.update(updates) if updates.any?
      end
    end
  end
end
