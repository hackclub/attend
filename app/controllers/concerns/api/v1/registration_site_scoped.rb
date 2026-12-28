module Api
  module V1
    # For the endpoints that set an event up to run its own registration
    # site. An event or series API key reaches them, and so does a signed-in
    # person who may manage the event's API tokens (an event admin): both can
    # already do everything these configure.
    module RegistrationSiteScoped
      extend ActiveSupport::Concern
      include Pundit::Authorization
      include Api::V1::ApiAuditing

      included do
        before_action :set_registration_site_event
      end

      private

      def set_registration_site_event
        @event = Event.find_by(id: params[:event_id]) || Event.find_by!(slug: params[:event_id])
        Current.event = @event

        if api_key_request?
          require_api_key_event_scope!(@event)
        else
          authorize @event, :manage_api_tokens?
        end
      end
    end
  end
end
