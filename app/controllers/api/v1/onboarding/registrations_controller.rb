module Api
  module V1
    module Onboarding
      # The registration as a whole: where it stands, what its event asks
      # for, and submitting it.
      class RegistrationsController < BaseController
        def show
          render json: { registration: serializer.overview }
        end

        # The event's form: which sections apply, what each select offers,
        # and the event's branding.
        def schema
          render json: { schema: serializer.schema }
        end

        # Accepts the code of conduct and submits. For a minor this is what
        # invites their guardian.
        def submit
          if steps.submitted?
            return render_problem("This registration has already been submitted.", code: "already_submitted", status: :conflict)
          end
          if registration.too_old_for_event?
            return render_problem(RegistrationForm::Profile::TOO_OLD_MESSAGE, code: "too_old", status: :conflict)
          end

          # Checked before anything is recorded, so a refused submission
          # leaves the registration as it was.
          if registration.requires_guardian? && registration.guardian_participant_events.empty?
            return render_problem("Add the guardian's details before submitting.", code: "guardian_missing",
              sections: [ "guardian" ])
          end
          if !registration.requires_guardian? && registration.emergency_contacts.empty?
            return render_problem("Add at least one emergency contact before submitting.", code: "emergency_contact_missing",
              sections: [ "emergency_contacts" ])
          end

          result = RegistrationForm::Submission.new(registration, user: current_user).call(
            accepted: ActiveModel::Type::Boolean.new.cast(params[:code_of_conduct_accepted]) || false,
            signature: params[:signature].to_s.strip,
            require_steps: false
          )
          return render_result_errors(result) unless result.ok?

          registration.update_columns(onboarding_step: steps.list.length - 1)
          audit_section(:submit)
          render json: { registration: serializer.overview }
        end

        # Signs out: the token stops working.
        def destroy
          registration_token.revoke!
          head :no_content
        end

        private

        # A withdrawn registration can still end its session.
        def refuse_inactive_registration
          super unless action_name == "destroy"
        end
      end
    end
  end
end
