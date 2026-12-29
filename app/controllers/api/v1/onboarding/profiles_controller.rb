module Api
  module V1
    module Onboarding
      class ProfilesController < BaseController
        before_action -> { require_editable!("profile") }, only: [ :update, :headshot ]

        def show
          render json: { profile: serializer.profile }
        end

        def update
          attributes = params.require(:profile).permit(*RegistrationForm::Profile::FIELDS)
          result = RegistrationForm::Profile.new(registration).save(attributes)

          # Someone the birthday ages out is saved and then held: the answer
          # says so, and carries the profile as it now stands.
          if result.code == :too_old
            fresh = serializer
            return render_problem(result.message, code: "too_old", errors: result.errors, status: :conflict,
              profile: fresh.profile, registration: fresh.overview)
          end
          return render_result_errors(result) unless result.ok?

          resume_submission_if_reopened
          render_saved(:profile, ->(fresh) { fresh.profile.merge(ignored_fields: result[:ignored_fields].map(&:to_s)) })
        end

        # multipart/form-data with the photo as `headshot`.
        def headshot
          file = params[:headshot]
          unless file.is_a?(ActionDispatch::Http::UploadedFile)
            return render_problem("Send the photo as a multipart file named headshot.", code: "invalid",
              errors: [ { field: "headshot", message: "Please choose a photo." } ])
          end

          participant = registration.participant
          # A throwaway participant runs the model's headshot checks (type,
          # size, whether it decodes) without touching the real record.
          error = Participant.new(headshot: file).tap(&:validate).errors.full_messages_for(:headshot).first
          return render_problem(error, code: "invalid", errors: [ { field: "headshot", message: error } ]) if error

          file.tempfile.rewind
          participant.headshot.attach(io: file.tempfile, filename: file.original_filename, content_type: file.content_type)
          render_saved(:profile, ->(fresh) { fresh.profile })
        end
      end
    end
  end
end
