module Api
  module V1
    # Where an event wants to hear about its registrations. The signing
    # secret is returned once, when the endpoint is created or its secret is
    # rotated, and never again.
    class WebhookEndpointsController < BaseController
      include Api::V1::RegistrationSiteScoped

      before_action :set_endpoint, only: [ :update, :destroy, :test, :rotate_secret ]

      def index
        render json: { webhook_endpoints: @event.webhook_endpoints.order(:created_at).map { |endpoint| endpoint_json(endpoint) } }
      end

      def create
        endpoint = @event.webhook_endpoints.new(endpoint_params.merge(user: api_audit_actor))

        if endpoint.save
          audit_api_change!(:record_create, endpoint, changed_fields: { "url" => [ nil, endpoint.url ] })
          render json: { webhook_endpoint: endpoint_json(endpoint, secret: true) }, status: :created
        else
          render_error(endpoint.errors.full_messages.to_sentence)
        end
      end

      # `enabled: true` switches an endpoint back on after Attend switched it
      # off for failing; `enabled: false` pauses it.
      def update
        @endpoint.assign_attributes(endpoint_params)
        return render_error(@endpoint.errors.full_messages.to_sentence) unless @endpoint.save

        unless params[:enabled].nil?
          enabled = ActiveModel::Type::Boolean.new.cast(params[:enabled])
          enabled ? @endpoint.enable! : @endpoint.disable!("Paused through the API")
        end

        audit_api_change!(:record_update, @endpoint, changed_fields: {})
        render json: { webhook_endpoint: endpoint_json(@endpoint) }
      end

      def destroy
        @endpoint.destroy!
        audit_api_change!(:record_destroy, @endpoint, changed_fields: {})
        head :no_content
      end

      # Sends a `webhook.test` delivery, so a receiver can be checked without
      # waiting for a registration to change.
      def test
        delivery = Webhooks::TestEvent.deliver_later(@endpoint)
        render json: { delivery: Api::V1::WebhookDeliveriesController.delivery_json(delivery) }, status: :accepted
      end

      def rotate_secret
        @endpoint.update!(secret: "#{WebhookEndpoint::SECRET_PREFIX}#{SecureRandom.urlsafe_base64(32)}")
        audit_api_change!(:record_update, @endpoint, changed_fields: {}, metadata: { rotated_secret: true })
        render json: { webhook_endpoint: endpoint_json(@endpoint, secret: true) }
      end

      private

      def set_endpoint
        @endpoint = @event.webhook_endpoints.find(params[:id])
      end

      def endpoint_params
        params.permit(:url, :description).to_h.compact
      end

      def endpoint_json(endpoint, secret: false)
        {
          id: endpoint.id,
          url: endpoint.url,
          description: endpoint.description,
          enabled: endpoint.enabled?,
          disabled_reason: endpoint.disabled_reason,
          event_types: Webhooks::RegistrationEvent::TYPES,
          last_success_at: endpoint.last_success_at&.iso8601,
          consecutive_failures: endpoint.consecutive_failures,
          created_at: endpoint.created_at.iso8601,
          **(secret ? { secret: endpoint.secret } : {})
        }
      end
    end
  end
end
