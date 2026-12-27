module Webhooks
  # Turns a change to a registration into deliveries for the event's webhook
  # endpoints.
  #
  # The payload says who and what changed, and nothing about their health,
  # travel or guardian: an endpoint is somebody else's server, and anything
  # more it needs it can ask the API for.
  module RegistrationEvent
    CREATED = "registration.created".freeze
    STATUS_CHANGED = "registration.status_changed".freeze
    TYPES = [ CREATED, STATUS_CHANGED ].freeze

    module_function

    # Called after a Registration::Transition commits.
    def dispatch(transition)
      registration = transition.participant_event
      return if registration.nil?

      endpoints = WebhookEndpoint.enabled.where(event_id: registration.event_id).to_a
      return if endpoints.empty?

      type = transition.from_status.nil? ? CREATED : STATUS_CHANGED
      payload = payload_for(type, transition, registration)

      endpoints.each do |endpoint|
        delivery = endpoint.webhook_deliveries.create!(event_type: type, payload: payload)
        WebhookDeliveryJob.perform_later(delivery.id)
      end
    end

    def payload_for(type, transition, registration)
      event = registration.event
      requirements = registration.registration_requirements

      {
        id: transition.id,
        type: type,
        created_at: transition.created_at.utc.iso8601,
        event: { id: event.id, slug: event.slug },
        registration: {
          id: registration.id,
          participant_id: registration.participant_id,
          status: transition.to_status,
          previous_status: transition.from_status,
          cause: transition.cause,
          # Who has to act next: "participant", "guardian" or null.
          waiting_on: (requirements.waiting_on&.to_s unless registration.withdrawn? || registration.rejected?)
        }
      }
    end
  end
end
