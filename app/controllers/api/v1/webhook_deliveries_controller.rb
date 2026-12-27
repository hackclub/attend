module Api
  module V1
    # The last month of deliveries to one webhook endpoint, newest first.
    class WebhookDeliveriesController < BaseController
      include Api::V1::RegistrationSiteScoped

      LIMIT = 100

      def self.delivery_json(delivery)
        {
          id: delivery.id,
          event_type: delivery.event_type,
          status: delivery.status,
          attempts: delivery.attempts,
          response_code: delivery.response_code,
          error: delivery.last_error,
          created_at: delivery.created_at.iso8601,
          delivered_at: delivery.delivered_at&.iso8601,
          payload: delivery.payload
        }
      end

      def index
        endpoint = @event.webhook_endpoints.find(params[:webhook_endpoint_id])
        deliveries = endpoint.webhook_deliveries.recent.limit(LIMIT)
        deliveries = deliveries.where(status: params[:status]) if WebhookDelivery.statuses.key?(params[:status].to_s)

        render json: { deliveries: deliveries.map { |delivery| self.class.delivery_json(delivery) } }
      end
    end
  end
end
