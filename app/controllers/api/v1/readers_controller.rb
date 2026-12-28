module Api
  module V1
    # An event's check-in readers, for the staff managing them from the app:
    # list them, approve one that is asking to be paired, rename or move one,
    # change its settings, unpair it. The readers themselves never call this
    # (see ReaderPairingsController and ReaderHeartbeatsController).
    class ReadersController < BaseController
      include ReaderSerialization

      before_action :set_event
      before_action :require_event_access, only: [ :index, :show ]
      before_action :require_event_write_access, only: [ :create, :update, :destroy ]
      before_action :set_reader, only: [ :show, :update, :destroy ]

      def index
        readers = @event.readers.active.includes(:scan_context, :paired_by, :operator).by_name

        render json: { readers: readers.map { |reader| reader_staff_json(reader) } }
      end

      def show
        render json: { reader: reader_staff_json(@reader) }
      end

      # Approves the pairing a reader is showing the short code for, pairing
      # it to this event.
      def create
        pairing = ReaderPairing.find_by_user_code(params.require(:user_code))
        unless pairing&.pending?
          return render json: { error: "No reader is waiting with that code" }, status: :not_found
        end

        reader = pairing.approve!(
          user: current_user,
          event: @event,
          name: params[:name],
          scan_context_id: params[:scan_context_id].presence || default_scan_context_id,
          settings: settings_param
        )
        return render_error(reader.errors.full_messages.to_sentence) unless reader.persisted?

        audit(:pair_reader, reader, user_code: pairing.formatted_user_code)
        render json: { reader: reader_staff_json(reader) }, status: :created
      rescue ReaderPairing::NotPending => e
        render json: { error: e.message }, status: :not_found
      end

      def update
        changes = {}
        changes[:name] = params[:name] if params.key?(:name)
        changes[:scan_context_id] = params[:scan_context_id] if params.key?(:scan_context_id)
        changes[:settings] = settings_param if params.key?(:settings)
        changes[:take_over] = true if ActiveModel::Type::Boolean.new.cast(params[:take_over])

        # A move to another event, by someone who can change that one too.
        if params[:move_to_event_id].present?
          destination = Event.find(params[:move_to_event_id])
          unless current_user.can_change_event?(destination)
            return render json: { error: "Forbidden" }, status: :forbidden
          end
          changes[:event] = destination
        end

        moved = changes[:event] && changes[:event] != @event
        if @reader.update_by(current_user, changes)
          audit(moved ? :move : :record_update, @reader, from_event_id: (@event.id if moved))
          render json: { reader: reader_staff_json(@reader) }
        else
          render_error(@reader.errors.full_messages.to_sentence)
        end
      end

      # Unpairs the reader. Its token stops working with its next request, and
      # the reader goes back to showing a pairing code.
      def destroy
        @reader.revoke!(by: current_user)
        audit(:unpair_reader, @reader)

        render json: { success: true }
      end

      private

      def set_event
        @event = Event.find(params[:event_id])
      end

      def require_event_access
        require_event_access!(@event)
      end

      def require_event_write_access
        require_event_write_access!(@event)
      end

      def set_reader
        @reader = @event.readers.active.includes(:scan_context, :paired_by, :operator).find(params[:id])
      end

      # The event's check-in point, for a pairing that names none.
      def default_scan_context_id
        @event.scan_contexts.find_by(checks_in: true)&.id
      end

      # Every key, known or not: Reader#merge_settings says which it refuses.
      def settings_param
        settings = params[:settings]
        settings.respond_to?(:to_unsafe_h) ? settings.to_unsafe_h : {}
      end

      def audit(action, reader, **metadata)
        AuditLog.log!(
          action: action,
          record: reader,
          actor: current_user,
          event: reader.event,
          changed_fields: reader.previous_changes.except("updated_at", "created_at", "token_digest"),
          metadata: metadata.compact.merge(reader_name: reader.name, via: "api")
        )
      end
    end
  end
end
