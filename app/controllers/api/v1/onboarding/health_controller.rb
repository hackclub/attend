module Api
  module V1
    module Onboarding
      # Medical, dietary and accessibility answers. All three are sent
      # together, each with its own section_response: "details",
      # "nothing_to_add", or "private" (they'd rather tell staff directly).
      class HealthController < BaseController
        before_action -> { require_editable!("health") }, only: :update

        def show
          render json: { health: serializer.health }
        end

        def update
          sent = params.require(:health)
          missing = RegistrationForm::Serializer::HEALTH_FIELDS.keys.reject { |section| sent[section].present? }
          if missing.any?
            return render_problem("Send medical, dietary and accessibility together.", code: "invalid",
              errors: missing.map { |section| { field: section.to_s, message: "#{section.to_s.humanize} is required" } })
          end

          attributes = RegistrationForm::Serializer::HEALTH_FIELDS.to_h do |section, fields|
            [ section, sent[section].permit(*fields, :clear_details) ]
          end
          unanswered = attributes.select { |_section, values| values[:section_response].blank? }.keys
          if unanswered.any?
            return render_problem("Each of medical, dietary and accessibility needs a section_response.", code: "invalid",
              errors: unanswered.map { |section| { field: "#{section}.section_response", message: "Please choose an answer" } })
          end

          result = RegistrationForm::Health.new(registration).save(**attributes)
          return render_result_errors(result) unless result.ok?

          resume_submission_if_reopened
          render_saved(:health, ->(fresh) { fresh.health })
        end
      end
    end
  end
end
