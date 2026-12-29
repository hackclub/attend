class StaffToolbox < ApplicationToolbox
  tool "List event staff, including the user IDs used in incident reports.", access: :read, scope: "events:read" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
    param :query, :string, "Filter by visible name or email", optional: true
  end
  def index
    require_event!
    authorize! Incident.new(event: current_event), :create?

    staff = current_event.event_role_assignments.includes(:user).order("users.email").map do |assignment|
      serialize_worker(assignment.user, role: assignment.role, pending_acceptance: assignment.pending_acceptance?)
    end
    render json: { staff: filter_workers(staff), url: event_staff_url(current_event) }
  end

  tool "List the volunteers on an event's roster.", access: :read, scope: "events:read" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
    param :query, :string, "Filter by visible name or email", optional: true
  end
  def volunteers
    require_event!
    authorize! current_event, :show?

    volunteers = current_event.event_volunteers.includes(:user).order("users.email").map do |volunteer|
      serialize_worker(volunteer.user, pending_acceptance: volunteer.pending_acceptance?)
    end
    render json: { volunteers: filter_workers(volunteers), url: event_staff_url(current_event) }
  end

  tool "List eligible assignees for a ticket you can assign, including tickets with no linked event.",
    access: :read, scope: "tickets:read" do
    param :ticket_id, :string, "Ticket ID"
    param :query, :string, "Filter by visible name or email", optional: true
  end
  def ticket_assignees
    ticket = Ticket.find(params[:ticket_id])
    authorize! ticket, :assign?
    Current.event = ticket.event

    event_ids = [ ticket.event_id ].compact.presence || ticket.sender_event_ids.presence
    events = event_ids ? Event.where(id: event_ids) : Event.within_support_window
    events = events.merge(policy_scope(Event)) unless ticket.event_id
    direct_staff = EventRoleAssignment.where(event_id: events.select(:id), role: User::SUPPORT_ROLES)
    series_staff = SeriesRoleAssignment.where(event_series_id: events.where.not(event_series_id: nil).select(:event_series_id))

    # The inbox picker includes previous assignees from tickets the caller can see.
    previous_assignees = policy_scope(Ticket).where.not(assigned_to_id: nil).select(:assigned_to_id)
    users = User.where(id: direct_staff.select(:user_id))
      .or(User.where(id: series_staff.select(:user_id)))
      .or(User.where(id: previous_assignees))
      .or(User.where(id: current_user.id))
      .order(:email)

    privacy_event_ids = event_ids || current_user.support_staff_event_ids
    assignees = users.filter_map do |user|
      next unless TicketPolicy.new(user, ticket).update?

      name = Ticket.worker_name_for(user, current_user, event_ids: privacy_event_ids)
      { user_id: user.id, name: (person_name(name) unless name == user.email), email: user.email }
    end
    render json: { assignees: filter_workers(assignees), url: ticket_url(ticket) }
  end

  private

  def serialize_worker(user, **attributes)
    name = user.display_name_or_fallback unless current_event.worker_hidden_from?(user, current_user)
    { user_id: user.id, name: person_name(name), email: user.email, **attributes }
  end

  def filter_workers(workers)
    query = params[:query].to_s.strip.downcase
    return workers if query.empty?

    workers.select do |worker|
      worker[:name].to_s.downcase.include?(query) ||
        (!anonymized? && worker[:email].to_s.downcase.include?(query))
    end
  end
end
