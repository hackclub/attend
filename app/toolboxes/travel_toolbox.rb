class TravelToolbox < ApplicationToolbox
  # Everyone's journeys to and from an event: the admin travel calendar, from
  # the same cache. One person's travel, and changing it, is in
  # ParticipantEventsToolbox.

  include ToolInput

  PICKUP_STATES = %w[awaiting_pickup collected checked_in pickup_not_needed].freeze
  UNSCHEDULED = "unscheduled".freeze

  tool "List every participant's journeys to and from an event, soonest first, with who still needs picking up. " \
       "The same list as the travel calendar: completed registrations only, one entry per direction. Times and dates " \
       "are in the event's time zone. counts covers the whole event; total is how many match your filters.",
    access: :read, scope: "participants:read" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
    param :direction, :string, "Only inbound (arriving) or outbound (leaving)", enum: Travel.directions.keys, optional: true
    param :date, :string, "Only this day, YYYY-MM-DD, or \"#{UNSCHEDULED}\" for journeys with no time yet", optional: true
    param :pickup_state, :string, "Only inbound journeys in this state", enum: PICKUP_STATES, optional: true
    param :limit, :integer, "Max results (default 50, max 200)", optional: true, default: 50
    param :offset, :integer, "Skip this many: pass the last response's next_offset for the next page", optional: true, default: 0
  end
  def index
    require_event!
    authorize! current_event, :view_participants?

    journeys = TravelCalendar::JourneyCache.fetch(current_event, include_addresses: include_addresses?)
    matching = filter(journeys)
    # The declared default is only advertised to clients, never filled in.
    limit = (params[:limit].presence || 50).to_i.clamp(1, 200)
    offset = [ params[:offset].to_i, 0 ].max
    page = matching.drop(offset).first(limit)
    next_offset = offset + page.size

    render json: {
      event: current_event.name,
      url: event_travel_url(current_event),
      time_zone: current_event.effective_timezone_identifier,
      travel_enabled: current_event.travel_enabled?,
      counts: counts(journeys),
      dates: journeys.filter_map { |journey| journey[:agenda_date]&.iso8601 }.uniq,
      total: matching.size,
      offset: offset,
      next_offset: (next_offset if page.any? && next_offset < matching.size),
      journeys: page.map { |journey| serialize_journey(journey) }
    }
  end

  private

  def include_addresses? = !anonymized? && current_user.can_view_participant_pii?(current_event)

  def filter(journeys)
    filters = passed(:direction, :date, :pickup_state).compact_blank
    check_choice!(filters, :direction, Travel.directions.keys)
    check_choice!(filters, :pickup_state, PICKUP_STATES)
    check_date!(filters, :date) unless filters[:date] == UNSCHEDULED
    date = parse_date(filters[:date]) if filters[:date]

    journeys.select do |journey|
      (!filters[:direction] || journey[:direction] == filters[:direction]) &&
        (!filters[:pickup_state] || journey[:pickup_state].to_s == filters[:pickup_state]) &&
        (!filters[:date] || journey[:agenda_date] == date)
    end
  end

  def serialize_journey(journey)
    {
      travel_id: journey[:id],
      participant_id: journey[:participant_id],
      participant_event_id: journey[:participant_event_id],
      name: person_name(journey[:participant_name]),
      preferred_name: person_name(journey[:participant_preferred_name]),
      url: attend_url(routes.travel_admin_event_participant_path(event_slug: current_event.slug, id: journey[:participant_event_id])),
      direction: journey[:direction],
      mode: journey[:mode],
      time: journey[:primary_time_at]&.in_time_zone(current_event.event_time_zone)&.iso8601,
      date: journey[:agenda_date]&.iso8601,
      # Airports and flight codes are all a flight puts in these. Any other
      # journey's are typed in, and can be a home address or name a driver.
      route: journey[:mode] == "plane" ? journey[:route] : typed(journey[:route]),
      reference: journey[:mode] == "plane" ? journey[:reference] : typed(journey[:reference]),
      notes: typed(journey[:details]),
      pickup_state: journey[:pickup_state]&.to_s,
      unaccompanied_minor: journey[:is_unaccompanied_minor],
      groups: journey[:groups].map { |group| group.slice(:id, :name) }
    }
  end

  # Text someone typed, which an anonymized connection doesn't get.
  def typed(text)
    anonymized? && text.present? ? Mcp::ResponseFilter::REDACTED : text
  end

  def counts(journeys)
    {
      total: journeys.size,
      inbound: journeys.count { |journey| journey[:direction] == "inbound" },
      outbound: journeys.count { |journey| journey[:direction] == "outbound" },
      scheduled: journeys.count { |journey| journey[:agenda_date].present? },
      unscheduled: journeys.count { |journey| journey[:agenda_date].nil? },
      **PICKUP_STATES.to_h { |state| [ state.to_sym, journeys.count { |journey| journey[:pickup_state].to_s == state } ] }
    }
  end
end
