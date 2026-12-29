module Api
  module V1
    module Onboarding
      # A minor's guardian: their name and how to reach them, and nothing
      # more. Attend emails the guardian once the registration is submitted,
      # and everything they agree to happens on Attend.
      class GuardiansController < BaseController
        before_action -> { require_section!(RegistrationForm::Steps::GUARDIAN) }
        before_action -> { require_editable!(RegistrationForm::Steps::GUARDIAN) }, only: :update

        def show
          render json: { guardian: serializer.guardian }
        end

        def update
          sent = params.require(:guardian).permit(:first_name, :last_name, :email, :phone, :relationship)
          if sent[:last_name].blank? || sent[:relationship].blank?
            return render_problem("A guardian needs a last name and a relationship.", code: "invalid", errors: [
              ({ field: "last_name", message: "Please enter your guardian's last name." } if sent[:last_name].blank?),
              ({ field: "relationship", message: "Please say how your guardian is related to you." } if sent[:relationship].blank?)
            ].compact)
          end

          result = RegistrationForm::Guardian.new(registration).save(
            { legal_first_name: sent[:first_name], legal_last_name: sent[:last_name], email: sent[:email], phone: sent[:phone] },
            relationship: sent[:relationship], require_details: true
          )
          return render_result_errors(result) unless result.ok?

          resume_submission_if_reopened
          render_saved(:guardian, ->(fresh) { fresh.guardian })
        end
      end
    end
  end
end
