module Admin
  # An event's check-in readers (Reader): which are paired, whether they are
  # reporting in, and the scan point and settings each takes from Attend.
  # Pairing one starts on the reader's own screen and is approved at
  # /readers/pair (::ReaderPairingsController), not here.
  class ReadersController < BaseController
    before_action :require_event_selected
    before_action :set_reader, only: [ :edit, :update, :destroy, :move, :take_over ]

    def index
      @readers = current_event.readers.active.includes(:scan_context, :operator).by_name.to_a
    end

    def edit
      prepare_form
    end

    def update
      changes = params.require(:reader).permit(:name, :scan_context_id, settings: Reader::SETTING_KEYS).to_h

      if @reader.update_by(current_user, changes)
        redirect_to admin_event_readers_path(current_event),
          notice: "#{@reader.name} updated. The reader picks the change up within #{Reader::HEARTBEAT_INTERVAL} seconds."
      else
        prepare_form
        render :edit, status: :unprocessable_entity
      end
    end

    # Unpairing. The row stays, so the scans it made still say which reader
    # made them.
    def destroy
      @reader.revoke!(by: current_user)
      redirect_to admin_event_readers_path(current_event),
        notice: "#{@reader.name} was unpaired. Its token no longer works, and the reader will show a pairing code again."
    end

    # To another event the person can change. They answer for its scans there.
    def move
      destination = Reader.manageable_events_for(current_user).where.not(id: current_event.id).find(params.require(:event_id))

      if @reader.update_by(current_user, event: destination)
        redirect_to admin_event_readers_path(current_event),
          notice: "#{@reader.name} moved to #{destination.name}. Scans it had queued for #{current_event.name} will be refused."
      else
        redirect_to edit_admin_event_reader_path(current_event, @reader), alert: @reader.errors.full_messages.to_sentence
      end
    end

    # Records the reader's scans under the current user from now on, which is
    # what gets a suspended reader scanning again.
    def take_over
      @reader.update_by(current_user, take_over: true)
      redirect_back fallback_location: admin_event_readers_path(current_event),
        notice: "#{@reader.name} now records its scans under your name."
    end

    private

    def set_reader
      @reader = current_event.readers.active.find(params[:id])
      @record = @reader
    end

    def prepare_form
      @scan_contexts = current_event.scan_contexts.to_a
      @may_show_freedom_waiver = Reader.may_show_freedom_waiver?(current_user, current_event)
      @other_events = Reader.manageable_events_for(current_user).where.not(id: current_event.id)
        .where("events.ends_at IS NULL OR events.ends_at > ?", 2.days.ago).order(:starts_at, :name).to_a
    end
  end
end
