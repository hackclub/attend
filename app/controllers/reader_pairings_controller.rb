# Where a staff member approves a check-in reader that is asking to be paired
# (see ReaderPairing). They get here by scanning the QR code on the reader's
# screen, or by typing the short code beside it.
#
# Outside /admin on purpose: it is opened on a phone, standing at the reader,
# by anyone who can change an event.
class ReaderPairingsController < ApplicationController
  before_action :require_sign_in
  before_action :set_events
  before_action :set_pairing, only: [ :approve, :deny ]

  def show
    @code = params[:code].to_s.strip
    return if @code.blank?

    @pairing = ReaderPairing.find_by_user_code(@code)
    return unless @pairing&.pending?

    @event = chosen_event
    @reader = Reader.new(event: @event, scan_context: @event.scan_contexts.find_by(checks_in: true), name: params[:name])
    prepare_form
  end

  def approve
    @event = @events.find(params.require(:event_id))
    settings = {}
    settings[:show_freedom_waiver] = params[:show_freedom_waiver] == "1" if params.key?(:show_freedom_waiver)

    @reader = @pairing.approve!(
      user: current_user,
      event: @event,
      name: params[:name],
      scan_context_id: params[:scan_context_id],
      settings: settings
    )

    if @reader.persisted?
      AuditLog.log!(
        action: :pair_reader,
        record: @reader,
        actor: current_user,
        event: @event,
        metadata: { reader_name: @reader.name, user_code: @pairing.formatted_user_code, ip: request.remote_ip, via: "web" }
      )
      render :approved
    else
      @code = @pairing.formatted_user_code
      prepare_form
      render :show, status: :unprocessable_entity
    end
  rescue ReaderPairing::NotPending
    redirect_to pair_reader_path(code: params[:code])
  end

  def deny
    @pairing.deny!
    redirect_to pair_reader_path, notice: "That pairing was refused. The reader will show a new code."
  end

  private

  def require_sign_in
    return if user_signed_in?

    # Sign-in comes back here (OmniauthCallbacksController#after_sign_in_path),
    # to the page for the code, whichever request found them signed out.
    store_location_for(:user, pair_reader_path(code: params[:code].presence))
    render :sign_in
  end

  # The events this person could pair a reader to. Running and upcoming ones
  # first: nobody pairs a reader to an event that is over.
  def set_events
    @events = Reader.manageable_events_for(current_user)
    render :no_events, status: :forbidden unless @events.exists?
  end

  def set_pairing
    @pairing = ReaderPairing.find_by_user_code(params[:code])
    redirect_to pair_reader_path(code: params[:code]) unless @pairing&.pending?
  end

  def event_options
    @events.order(Arel.sql("events.ends_at IS NOT NULL AND events.ends_at < NOW()"), :starts_at, :name)
  end

  # The event asked for, else the one they were last working on in the
  # admin, else the first that hasn't ended.
  def chosen_event
    @events.find_by(id: params[:event_id]) ||
      @events.find_by(id: session[:current_event_id]) ||
      event_options.first
  end

  def prepare_form
    @event_options = event_options.to_a
    @scan_contexts = @event.scan_contexts.to_a
    @may_show_freedom_waiver = @event.freedom_waivers_enabled? && Reader.may_show_freedom_waiver?(current_user, @event)
    # Something already paired with the serial this reader reports: most
    # likely the same device, wiped or unpaired, about to be listed twice.
    @same_serial = @pairing.serial.present? &&
      @event.readers.active.find_by(hardware: @pairing.hardware, serial: @pairing.serial)
  end
end
