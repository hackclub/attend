module Api
  module V1
    module Onboarding
      class TravelsController < BaseController
        DIRECTIONS = %w[inbound outbound].freeze
        TRAVEL_FIELDS = RegistrationForm::Serializer::TRAVEL_FIELDS + RegistrationForm::Serializer::TRAVEL_TIME_FIELDS
        LEG_FIELDS = %i[
          id flight_code departure_airport arrival_airport departure_time departure_time_zone
          arrival_time arrival_time_zone confirmation_code
        ].freeze

        before_action -> { require_section!("travel") }
        before_action -> { require_editable!("travel") }, only: [ :update, :um_proof ]

        def show
          render json: { travel: serializer.travel }
        end

        # Both directions at once, each replacing what was there. `legs` is
        # the whole list of flights: one that is left out is removed.
        def update
          sent = params.require(:travel)
          form = RegistrationForm::Travel.new(registration)

          attributes = DIRECTIONS.index_with { |direction| direction_attributes(sent[direction], form.public_send(direction)) }
          if (unknown = attributes.values.filter_map { |a| a[:unknown_leg] }.first)
            return render_problem("There's no flight with id #{unknown} on this registration.", code: "invalid",
              errors: [ { field: "legs", message: "Unknown flight id #{unknown}" } ])
          end

          result = form.save(inbound: attributes["inbound"], outbound: attributes["outbound"])
          return render_result_errors(result) unless result.ok?

          resume_submission_if_reopened
          render_saved(:travel, ->(fresh) { fresh.travel })
        end

        # multipart/form-data with the airline's booking confirmation as
        # `um_proof`. Needed before travel can be saved with
        # is_unaccompanied_minor set.
        def um_proof
          result = RegistrationForm::Travel.new(registration).upload_um_proof(params[:um_proof])
          return render_result_errors(result) unless result.ok?

          audit_section(:um_proof)
          render json: { registration: serializer.overview }, status: :created
        end

        private

        def direction_attributes(sent, record)
          return {} if sent.blank?

          attributes = sent.permit(*TRAVEL_FIELDS).to_h
          return attributes unless sent.key?(:legs)

          existing_ids = record.travel_legs.map { |leg| leg.id.to_s }
          legs = Array(sent[:legs]).select { |leg| leg.respond_to?(:permit) }.each_with_index.map do |leg, index|
            permitted = leg.permit(*LEG_FIELDS).to_h.merge("position" => index)
            if permitted["id"].present? && !existing_ids.include?(permitted["id"].to_s)
              return attributes.merge(unknown_leg: permitted["id"].to_s)
            end
            permitted
          end

          kept = legs.filter_map { |leg| leg["id"]&.to_s }
          removed = (existing_ids - kept).map { |id| { "id" => id, "_destroy" => "1" } }
          attributes.merge("travel_legs_attributes" => (legs + removed).each_with_index.to_h { |leg, i| [ i.to_s, leg ] })
        end
      end
    end
  end
end
