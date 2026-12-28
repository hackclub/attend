module Api
  module V1
    # A paired check-in reader reporting in. It calls this every
    # Reader::HEARTBEAT_INTERVAL seconds: it is both how Attend knows the
    # reader is alive and how the reader learns its event, scan point and
    # settings, and of any change staff make to them.
    #
    # The 401 a reader gets for an unknown or unpaired token (from
    # authenticate_reader!) tells it to forget the token and pair again, so
    # nothing here answers 401 for any other reason.
    class ReaderHeartbeatsController < BaseController
      include ReaderSerialization

      allows_reader only: :create
      before_action :require_reader!

      def create
        current_reader.record_heartbeat!(
          firmware_version: params[:firmware_version],
          queued_scans: params[:queued_scans],
          nfc: params[:nfc],
          uptime_seconds: params[:uptime_seconds]
        )

        render json: {
          reader: reader_device_json(current_reader),
          interval: Reader::HEARTBEAT_INTERVAL
        }
      end

      private

      def require_reader!
        return if current_reader

        render json: { error: "Only a reader can send a heartbeat" }, status: :forbidden
      end
    end
  end
end
