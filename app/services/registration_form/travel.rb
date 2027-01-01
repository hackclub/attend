module RegistrationForm
  # How the participant is getting to the event and home again.
  class Travel
    include TravelLegDateMerging
    include PhysicalDocumentUploads

    DIRECTIONS = %i[inbound outbound].freeze
    LABELS = { inbound: "Arrival", outbound: "Departure" }.freeze

    attr_reader :participant_event, :inbound, :outbound

    def initialize(participant_event)
      @participant_event = participant_event
      @inbound = participant_event.travel_inbound || participant_event.travels.build(direction: "inbound")
      @outbound = participant_event.travel_outbound || participant_event.travels.build(direction: "outbound")
    end

    # inbound and outbound are Travel attributes, with any flights under
    # travel_legs_attributes. Leg times are wall-clock, in the zone picked
    # for them or else their airport's.
    def save(inbound:, outbound:, um_proof: nil)
      inbound_params = ActiveSupport::HashWithIndifferentAccess.new(inbound.to_h)
      outbound_params = ActiveSupport::HashWithIndifferentAccess.new(outbound.to_h)

      errors = []
      errors << error("Please choose the status of your arrival travel", "inbound.arrangement_status") if inbound_params[:arrangement_status].blank?
      errors << error("Please choose the status of your departure travel", "outbound.arrangement_status") if outbound_params[:arrangement_status].blank?

      # Legs only mean anything for a flight.
      inbound_params.delete(:travel_legs_attributes) if inbound_params[:mode] != "plane"
      outbound_params.delete(:travel_legs_attributes) if outbound_params[:mode] != "plane"

      # Convert manual wall-clock leg times to UTC using their picked/airport timezone
      normalize_leg_times!(inbound_params)
      normalize_leg_times!(outbound_params)

      # Assign all attributes including travel_legs_attributes for proper nested handling
      @inbound.assign_attributes(inbound_params)
      @outbound.assign_attributes(outbound_params)

      # Declaring the airline UM service requires proof of the booking — this is a
      # hard blocker so unverifiable "I'm under 18 so I'm a UM" claims can't proceed.
      um_declared = um_declared_in?(inbound_params) || um_declared_in?(outbound_params)
      if um_declared && um_proof.blank? && !participant_event.um_proof.attached?
        errors << error("Unaccompanied minor: please upload proof of your UM booking with the airline (e.g. a booking confirmation showing the unaccompanied minor service)", "um_proof")
      end

      if um_declared && um_proof.present? && (proof_error = um_proof_error(um_proof))
        errors << error(proof_error, "um_proof")
      end

      return Result.from_errors(errors) if errors.any?

      saved = false
      ::Travel.transaction do
        if @inbound.valid? && @outbound.valid?
          @inbound.save!
          @outbound.save!
          saved = true
        else
          raise ActiveRecord::Rollback
        end
      end

      return Result.from_errors(validation_errors) unless saved

      attach_um_proof!(um_proof) if um_declared && um_proof.present?
      Result.success
    end

    # A proof of booking sent ahead of the travel details themselves, which
    # is how the API takes it. Returns a Result.
    def upload_um_proof(file)
      if (proof_error = um_proof_error(file))
        return Result.failure(proof_error, field: "um_proof")
      end

      attach_um_proof!(file)
      Result.success
    end

    private

    def error(message, field) = { field: field, message: message }

    def attach_um_proof!(proof)
      participant_event.um_proof.attach(
        io: proof.tempfile, filename: proof.original_filename, content_type: sniffed_upload_content_type(proof), identify: false
      )
      # New evidence always goes back through review, even if previously decided.
      participant_event.update!(um_status: :pending, um_verified_at: nil, um_verified_by: nil)
    end

    def validation_errors
      errors = []
      { inbound: @inbound, outbound: @outbound }.each do |direction, travel|
        label = LABELS.fetch(direction)
        errors << error("#{label} travel: #{travel.errors.full_messages.join(', ')}", direction.to_s) if travel.errors.any?
      end
      { inbound: @inbound, outbound: @outbound }.each do |direction, travel|
        label = LABELS.fetch(direction)
        travel.travel_legs.each_with_index do |leg, i|
          next unless leg.errors.any?

          errors << error("#{label} flight leg #{i + 1}: #{leg.errors.full_messages.join(', ')}", "#{direction}.legs[#{i}]")
        end
      end
      errors
    end

    # Checked from the file itself, as PhysicalDocumentUploads does: staff open
    # what is attached here as an image or a PDF.
    def um_proof_error(file)
      return "Unaccompanied minor: please upload the proof of your booking as a file" unless file.is_a?(ActionDispatch::Http::UploadedFile)
      return "Unaccompanied minor: your proof of booking must be less than 25MB" if file.size > ParticipantEvent::UM_PROOF_MAX_BYTES

      content_type = sniffed_upload_content_type(file)
      if !content_type.in?(ParticipantEvent::UM_PROOF_CONTENT_TYPES) || (content_type == "application/pdf" && !valid_pdf_upload?(file))
        "Unaccompanied minor: your proof of booking must be a photo (JPEG, PNG, WebP, HEIC) or a PDF"
      end
    end

    def um_declared_in?(travel_params)
      travel_params[:arrangement_status] == "confirmed" &&
        travel_params[:mode] == "plane" &&
        ActiveRecord::Type::Boolean.new.cast(travel_params[:is_unaccompanied_minor])
    end
  end
end
