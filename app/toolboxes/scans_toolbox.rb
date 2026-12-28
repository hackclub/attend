class ScansToolbox < ApplicationToolbox
  tool "List an event's scan contexts, including which ones check participants in or mark travel pickups.",
    access: :read, scope: "events:read" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
  end
  def contexts
    require_event!
    authorize! current_event, :show?
    render json: { scan_contexts: current_event.scan_contexts.map { |context| serialize_context(context) } }
  end

  tool "List an event's participant scans, newest first.", access: :read, scope: "participants:read" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
    param :scan_context_id, :string, "Scan context ID from scans_contexts", optional: true
    param :participant_event_id, :string, "Registration ID from participant_events_index", optional: true
    param :limit, :integer, "Page size (default 30, max 100)", optional: true, default: 30
    param :offset, :integer, "Offset from the previous page's next_offset", optional: true
  end
  def index
    require_event!
    authorize! current_event, :view_participants?
    scope = Scan.for_event(current_event).recent.includes(:user, :reader, :scan_context, participant_event: [ :event, :participant ])
    scope = scope.where(scan_context_id: scan_context!.id) if params[:scan_context_id].present?
    scope = scope.where(participant_event_id: registration!.id) if params[:participant_event_id].present?
    scans, paging = paginate(scope, max: 100)
    render json: { scans: scans.map { |scan| serialize_scan(scan) }, **paging }
  end

  tool "Permanently remove a registration's scans in one context. This can undo check-in.",
    access: :write, scope: "participants:write" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
    param :participant_event_id, :string, "Registration ID from participant_events_index"
    param :scan_context_id, :string, "Scan context ID from scans_contexts"
  end
  def undo
    require_event!
    authorize! current_event, :update?
    authorize! current_event, :view_participants?
    registration = registration!
    context = scan_context!

    deleted_count = registration.with_lock do
      deleted_count = registration.scans.for_context(context).destroy_all.size
      AuditLog.log!(action: :undo_check_in, record: registration, actor: current_user, event: current_event,
        changed_fields: {}, metadata: mcp_audit_metadata.merge(
          deleted_scans: deleted_count, scan_context_id: context.id, scan_context_name: context.name,
          participant_name: participant_name(registration.participant)
        ))
      deleted_count
    end

    render json: { success: true, deleted_scans: deleted_count, participant_event_id: registration.id,
                  scan_context_id: context.id, url: registration_url(registration) }
  end

  private

  def registration!
    current_event.participant_events.find_by(id: params[:participant_event_id]) ||
      halt(error: "Participant not found for this event")
  end

  def scan_context!
    current_event.scan_contexts.find_by(id: params[:scan_context_id]) || halt(error: "Invalid scan context")
  end

  def serialize_context(context)
    return unless context

    {
      id: context.id, name: context.name, kind: context.effective_kind, usage_note: context.usage_note, checks_in: context.checks_in,
      is_travel_pickup: context.is_travel_pickup, position: context.position,
      starts_at: context.starts_at&.in_time_zone(current_event.event_time_zone)&.iso8601,
      ends_at: context.ends_at&.in_time_zone(current_event.event_time_zone)&.iso8601,
      url: event_scan_contexts_url(current_event)
    }
  end

  def serialize_scan(scan)
    worker = scan.user
    worker_name = current_event.worker_hidden_from?(worker, current_user) ? worker.email : worker.display_name_or_fallback
    {
      id: scan.id, participant_id: scan.participant_event.participant_id,
      participant_event_id: scan.participant_event_id, participant_name: participant_name(scan.participant_event.participant),
      scan_context: serialize_context(scan.scan_context), scanned_at: scan.scanned_at, scanned_by: person_name(worker_name),
      reader: scan.reader && { id: scan.reader.id, name: scan.reader.name },
      client_scan_id: scan.client_scan_id, source: scan.source, created_at: scan.created_at,
      url: registration_url(scan.participant_event)
    }
  end
end
