module Api
  module V1
    # The Registration API: what a participant does to their own registration,
    # for an event that runs its own registration site.
    #
    # Every request carries a RegistrationToken, which names one registration.
    # There is no id in any path: the token is the scope, so there is no way
    # to ask for someone else's.
    module Onboarding
      class BaseController < ActionController::API
        ALLOWED_METHODS = "GET, PUT, POST, DELETE, OPTIONS".freeze
        ALLOWED_HEADERS = "Authorization, Content-Type".freeze

        before_action :authenticate_registration_token!
        before_action :allow_registration_site_origin
        before_action :refuse_inactive_registration, unless: -> { request.get? || request.head? }

        attr_reader :registration, :registration_token

        rescue_from ActiveRecord::RecordNotFound do
          render_problem("Not found", code: "not_found", status: :not_found)
        end

        rescue_from ActionController::ParameterMissing do |exception|
          render_problem("Missing required parameter: #{exception.param}", code: "parameter_missing", status: :bad_request)
        end

        # A value that isn't one of a select's options (schema.options lists
        # them). Raised as the answer is assigned, before anything is saved.
        rescue_from ArgumentError do |exception|
          match = exception.message.match(/\A'(.*)' is not a valid (\w+)\z/m)
          raise exception unless match

          render_problem("#{match[1].inspect} isn't one of the options for #{match[2]}.", code: "invalid",
            errors: [ { field: match[2], message: "Not one of the allowed values" } ])
        end

        rescue_from ActiveRecord::RecordInvalid do |exception|
          render_problem(exception.record.errors.full_messages.to_sentence, code: "invalid",
            errors: exception.record.errors.map { |error| { field: error.attribute.to_s, message: error.full_message } })
        end

        private

        def authenticate_registration_token!
          @registration_token = RegistrationToken.find_by_token(bearer_token)
          return render_problem("Unauthorized", code: "unauthorized", status: :unauthorized) unless @registration_token

          # Banned since the session started. Checked on every request, so
          # the token is no use to them while the ban stands.
          user = @registration_token.user
          if !user.admin? && Ban.user_banned?(user)
            return render_problem(Api::V1::RefusesBannedUsers::BANNED_MESSAGE, code: "banned", status: :forbidden)
          end

          @registration = @registration_token.participant_event
          @registration_token.touch_last_used!
          Current.user = @registration_token.user
          Current.event = @registration.event
        end

        def bearer_token
          header = request.headers["Authorization"]
          header.split(" ").last if header&.start_with?("Bearer ")
        end

        def current_user = registration_token&.user
        def event = registration.event

        # Browsers only. A request from the event's own site may read the
        # answer; any other origin gets no CORS headers, and the browser
        # keeps the response from the page that asked. Server-to-server calls
        # send no Origin and aren't affected.
        def allow_registration_site_origin
          origin = request.headers["Origin"]
          return if origin.blank?

          response.set_header("Vary", "Origin")
          return unless event.registration_site_origin?(origin)

          response.set_header("Access-Control-Allow-Origin", origin)
          response.set_header("Access-Control-Expose-Headers", "Retry-After")
        end

        # Staff ended this registration. It can still be read.
        def refuse_inactive_registration
          return unless registration.withdrawn? || registration.rejected?

          render_problem("This registration is #{registration.status} and can't be changed.", code: "inactive", status: :forbidden)
        end

        def steps
          @steps ||= RegistrationForm::Steps.new(registration)
        end

        def serializer
          RegistrationForm::Serializer.new(registration.reload.tap(&:reset_document_memoisation!), headshot_url: headshot_url)
        end

        # For before_action: refuses a write to a section the participant
        # can't change right now, and says why.
        def require_editable!(step)
          return render_problem("This event doesn't ask for that.", code: "not_applicable", status: :not_found) unless steps.include?(step)
          return if steps.editable?(step)

          if registration.too_old_for_event?
            render_problem(RegistrationForm::Profile::TOO_OLD_MESSAGE, code: "too_old", status: :conflict)
          else
            render_problem("This registration has been submitted and can't be edited.", code: "locked", status: :conflict)
          end
        end

        def require_section!(step)
          return if steps.include?(step)

          render_problem("This event doesn't ask for that.", code: "not_applicable", status: :not_found)
        end

        def render_problem(message, code:, status: :unprocessable_entity, errors: nil, **extra)
          render json: { error: message, code: code, errors: errors, **extra }.compact, status: status
        end

        def render_result_errors(result)
          render_problem(result.message, code: (result.code || :invalid).to_s, errors: result.errors,
            **result.data.slice(:sections, :providers, :verification_status, :verification_url))
        end

        # After a section saves: keep the wizard's own bookmark level with
        # what is on file, so someone who later opens Attend lands where they
        # really are, then say where the registration stands.
        def render_saved(section, payload, status: :ok)
          advance_onboarding_step
          audit_section(section)
          fresh = serializer
          render json: { section => payload.respond_to?(:call) ? payload.call(fresh) : payload, registration: fresh.overview },
            status: status
        end

        # Someone who had already submitted and was sent back for one missing
        # section has just saved it. If nothing else is missing the
        # submission picks up where it stopped, which is what prepares the
        # waiver and invites a guardian who was only added now.
        def resume_submission_if_reopened
          registration.reload.reset_document_memoisation!
          return unless registration.code_of_conduct_accepted_at.present? && registration.requires_guardian?
          return if RegistrationForm::Steps.new(registration).missing_step_after_submission

          RegistrationForm::Submission.new(registration, user: current_user).finish
        end

        def advance_onboarding_step
          registration.reload
          fresh_steps = RegistrationForm::Steps.new(registration)
          serializer = RegistrationForm::Serializer.new(registration)
          reached = fresh_steps.list.index do |step|
            step == RegistrationForm::Steps::REVIEW ||
              !serializer.section_complete?(RegistrationForm::Serializer.section_key(step))
          end
          return if reached.nil? || reached <= registration.onboarding_step

          registration.update_columns(onboarding_step: reached, updated_at: Time.current)
        end

        def audit_section(section)
          AuditLog.log!(
            action: :record_update,
            record: registration,
            actor: current_user,
            event: event,
            changed_fields: {},
            metadata: {
              source: "registration_api", section: section.to_s, registration_token_id: registration_token.id,
              ip: request.remote_ip, user_agent: request.user_agent
            }
          )
        rescue StandardError => e
          Rails.logger.error("[RegistrationApi] Failed to write audit log: #{e.class} - #{e.message}")
          Sentry.capture_exception(e) if defined?(Sentry)
        end

        def headshot_url
          participant = registration.participant
          return nil unless participant.headshot.attached?

          path = Rails.application.routes.url_helpers.rails_storage_proxy_path(
            participant.headshot, only_path: true, expires_at: 2.weeks.from_now.beginning_of_week
          )
          "#{request.protocol}#{request.host_with_port}#{path}"
        rescue StandardError
          nil
        end
      end
    end
  end
end
