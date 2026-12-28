module Api
  module V1
    # A check-in reader pairing itself, the way a TV signs in (see
    # ReaderPairing). The reader starts a pairing and polls it with no
    # credential but the secret it was handed; a staff member looks the short
    # code up here and approves it through Api::V1::ReadersController#create,
    # or refuses it here.
    class ReaderPairingsController < BaseController
      include ReaderSerialization

      # The reader has no token yet: getting one is the point.
      skip_before_action :authenticate_token!, :authorize_token_scope!, only: [ :create, :poll ]
      before_action :require_staff!, only: [ :show, :deny ]
      before_action :set_pending_pairing, only: [ :show, :deny ]
      before_action :never_cache, only: [ :create, :poll ]

      def create
        pairing = ReaderPairing.start!(
          hardware: params[:hardware],
          serial: params[:serial],
          firmware_version: params[:firmware_version]
        )

        render json: {
          device_code: pairing.device_code,
          user_code: pairing.formatted_user_code,
          verification_url: pair_reader_url(code: pairing.formatted_user_code),
          expires_in: pairing.expires_in,
          interval: ReaderPairing::POLL_INTERVAL
        }, status: :created
      end

      def poll
        pairing = ReaderPairing.find_by_device_code(params.require(:device_code))
        return render_gone unless pairing

        case pairing.poll!
        in :pending
          render json: { status: "pending" }
        in [ :paired, reader ]
          render json: {
            status: "paired",
            token: reader.token,
            reader: reader_device_json(reader),
            interval: Reader::HEARTBEAT_INTERVAL
          }
        in :gone
          render_gone
        end
      rescue ReaderPairing::TooFast
        response.set_header("Retry-After", ReaderPairing::POLL_INTERVAL.to_s)
        render json: { error: "Polling too fast. Wait #{ReaderPairing::POLL_INTERVAL} seconds between polls." },
          status: :too_many_requests
      end

      # What a staff member sees before approving: which reader is asking.
      def show
        render json: {
          pairing: {
            user_code: @pairing.formatted_user_code,
            hardware: @pairing.hardware,
            serial: @pairing.serial,
            firmware_version: @pairing.firmware_version,
            expires_in: @pairing.expires_in,
            already_paired: already_paired_json(@pairing)
          }
        }
      end

      # "This isn't my reader": the code stops working and the reader, at its
      # next poll, starts over with a new one. Takes no event, like the
      # lookup: someone refusing a reader hasn't chosen one.
      def deny
        @pairing.deny!
        # Refused, or approved by someone else in the meantime.
        return render_not_waiting unless @pairing.denied?

        render json: { success: true }
      end

      private

      def set_pending_pairing
        @pairing = ReaderPairing.find_by_user_code(params[:user_code])
        render_not_waiting unless @pairing&.pending?
      end

      def render_not_waiting
        render json: { error: "No reader is waiting with that code" }, status: :not_found
      end

      # Readers already paired with the serial this one reports: most likely
      # the same device, wiped or unpaired on its own side, about to be listed
      # twice. Only at events the caller can open, so a serial never tells
      # them about an event that isn't theirs. The serial is the device's own
      # claim, as everything else here is.
      def already_paired_json(pairing)
        return [] if pairing.serial.blank?

        Reader.active
          .where(hardware: pairing.hardware, serial: pairing.serial)
          .where(event_id: Reader.visible_events_for(current_user).select(:id))
          .includes(:event)
          .by_name
          .map { |reader| { id: reader.id, name: reader.name, event_id: reader.event_id, event_name: reader.event.name } }
      end

      # Expired, refused, already collected, or never known: all the same to
      # the reader, which starts a new pairing.
      def render_gone
        render json: { error: "This pairing is no longer valid. Start a new one." }, status: :gone
      end

      # Looking a code up tells you a reader is waiting to be paired, and
      # refusing one sends a reader back to the start, so both take someone
      # who could approve it: a person who can change an event.
      def require_staff!
        return if current_user&.global_admin? || Reader.manageable_events_for(current_user).exists?

        render json: { error: "Forbidden" }, status: :forbidden
      end

      # These answers carry secrets.
      def never_cache
        response.set_header("Cache-Control", "no-store")
      end
    end
  end
end
