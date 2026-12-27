module Api
  module V1
    module Onboarding
      class AccommodationsController < BaseController
        before_action -> { require_section!("accommodation") }
        before_action -> { require_editable!("accommodation") }, only: :update

        def show
          render json: { accommodation: serializer.accommodation }
        end

        def update
          attributes = params.require(:accommodation).permit(
            *RegistrationForm::Serializer::ACCOMMODATION_FIELDS, preferred_roommate_genders: []
          )
          result = RegistrationForm::Accommodation.new(registration).save(attributes)
          return render_result_errors(result) unless result.ok?

          resume_submission_if_reopened
          render_saved(:accommodation, ->(fresh) { fresh.accommodation })
        end
      end
    end
  end
end
