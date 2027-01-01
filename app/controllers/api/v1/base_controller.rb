module Api
  module V1
    class BaseController < ActionController::API
      include ReplicaReadRouting

      before_action :authenticate_token!
      before_action :authorize_token_scope!
      # After authentication, so tokens are always looked up on the primary.
      # A no-op unless replica reads are switched on (ReplicaReads).
      route_reads_to_replica

      attr_reader :current_user, :current_token, :current_event_from_api_key,
                  :current_series_from_api_key, :current_series_api_token,
                  :current_event_api_token, :current_reader

      # An id that doesn't resolve is a 404 with a JSON body, not the HTML
      # error page ActionController::API would otherwise hand a client.
      rescue_from ActiveRecord::RecordNotFound do
        render json: { error: "Not found" }, status: :not_found
      end

      # Controllers that authorize through Pundit get a JSON 403 rather than
      # an exception (and an error report) for a caller who isn't allowed.
      rescue_from Pundit::NotAuthorizedError do
        render json: { error: "Forbidden" }, status: :forbidden
      end

      # params.require on a body that doesn't have the key: tell the client
      # which one, in the same shape as every other API error.
      rescue_from ActionController::ParameterMissing do |exception|
        render json: { error: "Missing required parameter: #{exception.param}" }, status: :bad_request
      end

      class_attribute :required_scope, instance_writer: false, default: nil
      class_attribute :action_scopes, instance_writer: false, default: {}.freeze

      # Declares the GlobalApiToken scope that reaches this controller, or with
      # `only:` just those actions. A scoped token can call nothing else, so
      # leaving it unset keeps a controller (or action) full-access only.
      def self.requires_scope(scope, only: nil)
        if only
          self.action_scopes = action_scopes.merge(Array(only).to_h { |action| [ action.to_s, scope ] }).freeze
        else
          self.required_scope = scope
        end
      end

      # The actions a check-in reader's token reaches. A reader token is
      # refused everywhere it isn't named here, so a new endpoint is closed to
      # readers until someone decides otherwise.
      class_attribute :reader_actions, instance_writer: false, default: [].freeze

      def self.allows_reader(only:)
        self.reader_actions = (reader_actions + Array(only).map(&:to_s)).uniq.freeze
      end

      private

      # Headshot links stop working between one and two weeks after they're
      # handed out. The date only moves once a week, so a client keeps getting
      # the same address in between and its image cache still works.
      def headshot_url_expiry
        2.weeks.from_now.beginning_of_week
      end

      # Scope narrowing applies to global API tokens only: mobile tokens are a
      # signed-in human with their own permissions, and event API keys are
      # already restricted per-controller.
      def authorize_token_scope!
        return unless current_token.is_a?(GlobalApiToken)
        return if current_token.permits?(action_scopes.fetch(action_name, required_scope))

        render json: {
          error: "This token is limited to: #{current_token.scope_labels.join(', ')}"
        }, status: :forbidden
      end

      def authenticate_token!
        token = extract_bearer_token

        # A reader token is only ever looked up as one: it never falls through
        # to the kinds below.
        return authenticate_reader!(token) if token&.start_with?(Reader::TOKEN_PREFIX)

        @current_token = MobileToken.find_by_token(token)
        if @current_token
          @current_user = @current_token.user
          @current_token.touch_last_used!
          Current.user = @current_user

          # Signal to mobile app when token needs refresh
          if @current_token.needs_refresh?
            response.set_header("X-Token-Refresh-Recommended", "true")
          end
          return
        end

        global_token = GlobalApiToken.find_by_token(token)
        # Re-check global_admin at request time so a demoted owner's token
        # stops working even though the token row is still active.
        if global_token&.user&.global_admin?
          @current_token = global_token
          @current_user = global_token.user
          @current_token.touch_last_used!
          Current.user = @current_user
          return
        end

        event_token = EventApiToken.find_by_token(token)
        if event_token
          # Deliberately not @current_token: that reader is the mobile-token
          # contract (revoke!/refresh!), and an API key is not refreshable.
          @current_event_api_token = event_token
          @current_event_from_api_key = event_token.event
          event_token.touch_last_used!
          return
        end

        series_token = SeriesApiToken.find_by_token(token)
        if series_token
          # Deliberately not @current_token: that reader is the mobile-token
          # contract (revoke!/refresh!), and an API key is not refreshable.
          @current_series_api_token = series_token
          @current_series_from_api_key = series_token.event_series
          series_token.touch_last_used!
          return
        end

        @current_event_from_api_key = Event.find_by_api_key(token)
        if @current_event_from_api_key
          return
        end

        render json: { error: "Unauthorized" }, status: :unauthorized
      end

      # A check-in reader (Reader). Unknown and unpaired tokens get the 401
      # that tells a reader to forget its token and pair again. A live one is
      # refused, here and so before any controller code runs, on every action
      # that hasn't opted in with `allows_reader`.
      #
      # The reader acts for its operator, the staff member who answers for its
      # scans: they are the current user for the request, or nobody when the
      # operator's account is gone. Whether that still lets the reader scan is
      # require_reader_event!'s to say.
      def authenticate_reader!(token)
        reader = Reader.find_by_token(token)
        return render json: { error: "Unauthorized" }, status: :unauthorized unless reader

        unless reader_actions.include?(action_name)
          return render json: { error: "A reader token can't be used for this" }, status: :forbidden
        end

        @current_reader = reader
        @current_user = reader.operator
        Current.user = @current_user
      end

      # Renders 403 and returns false unless the calling reader may act on
      # `event` right now: it is paired to that event, and its operator can
      # still change it. Never a 401, which would make the reader forget a
      # token that is still good.
      def require_reader_event!(event)
        message = if current_reader.event_id != event.id
          "This reader is not paired to this event"
        else
          current_reader.suspension_reason
        end
        return true unless message

        render json: { error: message }, status: :forbidden
        false
      end

      def extract_bearer_token
        header = request.headers["Authorization"]
        return nil unless header&.start_with?("Bearer ")

        header.split(" ").last
      end

      # Read-your-own-writes is per credential here: there's no session. Keyed
      # on the credential authenticate_token! resolved, so a caller sending
      # tokens that don't authenticate never gets a cache entry.
      def replica_reads_principal
        credential = @current_token || @current_event_api_token || @current_series_api_token || @current_reader
        return "#{credential.class.name}:#{credential.id}" if credential
        return "event_api_key:#{@current_event_from_api_key.id}" if @current_event_from_api_key

        nil
      end

      # True when the caller authenticated with an API key rather than a
      # person. There is no current_user on these requests, so endpoints that
      # need one have to keep them out explicitly.
      def api_key_request?
        current_event_from_api_key.present? || current_series_from_api_key.present?
      end

      # An event API key may only act on the one event it was issued for; a
      # series API key may act on every event inside its series. That breadth
      # is the whole point of a series key — one credential for a series that
      # runs many events.
      def api_key_scoped_to_event?(event)
        return true if current_event_from_api_key && current_event_from_api_key.id == event.id
        return true if current_series_from_api_key && event.event_series_id == current_series_from_api_key.id

        false
      end

      # Renders 403 and returns false when the current API key can't act on
      # `event`, so callers can `return unless require_api_key_event_scope!(...)`.
      def require_api_key_event_scope!(event)
        return true if api_key_scoped_to_event?(event)

        render json: { error: "API key is not valid for this event" }, status: :forbidden
        false
      end

      def require_event_access!(event)
        # API keys authenticate without a user. Endpoints that accept a key
        # branch on api_key_request? before reaching here; the rest need a
        # person, and would otherwise raise on nil instead of answering.
        if current_user.nil?
          render json: { error: "API key is not authorized for this action" }, status: :forbidden
          return
        end

        unless current_user.can_access_event?(event)
          render json: { error: "Forbidden" }, status: :forbidden
        end
      end

      # require_event_access! for actions that change something. Any event
      # role passes the read gate, including read_only, so every write behind
      # it needs this one instead.
      def require_event_write_access!(event)
        if current_user.nil?
          render json: { error: "API key is not authorized for this action" }, status: :forbidden
          return
        end

        unless current_user.can_change_event?(event)
          render json: { error: "Forbidden" }, status: :forbidden
        end
      end

      # For before_action, where a render halts the chain:
      #   before_action -> { require_global_admin!("Only global admins can ...") }
      # API keys have no user, so they're refused here too.
      def require_global_admin!(message)
        return if current_user&.global_admin?

        render json: { error: message }, status: :forbidden
      end

      def render_error(message, status: :unprocessable_entity)
        render json: { error: message }, status: status
      end
    end
  end
end
