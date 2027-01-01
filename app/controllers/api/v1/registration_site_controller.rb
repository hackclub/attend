module Api
  module V1
    # The origins of the event's own registration site: which browsers may
    # call the Registration API, and where the hosted signing page may send
    # people back to.
    class RegistrationSiteController < BaseController
      include Api::V1::RegistrationSiteScoped

      def show
        render json: { registration_site: registration_site_json }
      end

      def update
        origins = params.require(:registration_site).permit(origins: [])[:origins]
        return render_error("Send `origins` as a list, e.g. [\"https://register.example.com\"].") unless origins.is_a?(Array)

        if @event.update(registration_site_origins: origins)
          audit_api_change!(:record_update, @event)
          render json: { registration_site: registration_site_json }
        else
          render_error(@event.errors.full_messages.to_sentence)
        end
      end

      private

      def registration_site_json
        { origins: @event.registration_site_origins }
      end
    end
  end
end
