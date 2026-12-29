module Api
  module V1
    module Onboarding
      # The documents the participant signs. Signing itself happens on a page
      # Attend hosts: ask for a signing session, send the participant to its
      # URL, and they come back to the site when they're done.
      class DocumentsController < BaseController
        include OptionalDocumentEnrolment

        def index
          render json: { documents: serializer.documents }
        end

        # Gets the documents ready and returns a short-lived link to the hosted
        # signing page. `return_url` has to be on one of the event's
        # registration site origins.
        def signing_session
          return_url = params[:return_url].to_s.strip
          unless event.registration_site_url?(return_url)
            return render_problem(
              "return_url has to be on one of this event's registration site origins.", code: "return_url_not_allowed",
              errors: [ { field: "return_url", message: "Not one of the event's registration site origins" } ]
            )
          end

          form = RegistrationForm::Documents.new(registration)
          if form.paused?
            return render_problem("Documents aren't ready to sign yet. The registration can be submitted without them.",
              code: "documents_paused", status: :conflict)
          end
          if form.missing_guardian?
            return render_problem("Add the guardian's details first.", code: "needs_guardian_details", status: :conflict)
          end

          form.prepare!
          token = RegistrationToken.generate_for(registration, user: current_user, purpose: :signing, return_url: return_url)
          audit_section(:signing_session)

          render json: {
            url: Rails.application.routes.url_helpers.registration_signing_url(token.token, host: request.host_with_port, protocol: request.protocol),
            expires_at: token.expires_at.iso8601,
            documents: serializer.documents
          }, status: :created
        end

        # Optional documents: waivers for activities the participant chooses.
        def add_optional
          document = event.custom_documents.active.find(params[:id])
          unless document.optional? && document.relevant_to?(registration)
            return render_problem("That document isn't available to add.", code: "not_applicable", status: :not_found)
          end

          enrol_in_optional_document(registration, document)
          audit_section(:optional_document_added)
          render json: { documents: serializer.documents, registration: serializer.overview }
        end

        def remove_optional
          document = event.custom_documents.active.find(params[:id])
          unless document.optional? && withdraw_from_optional_document(registration, document)
            return render_problem("That document hasn't been added.", code: "not_applicable", status: :not_found)
          end

          audit_section(:optional_document_removed)
          render json: { documents: serializer.documents, registration: serializer.overview }
        end
      end
    end
  end
end
