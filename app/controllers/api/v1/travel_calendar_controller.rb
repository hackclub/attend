module Api
  module V1
    class TravelCalendarController < BaseController
      include Pundit::Authorization

      before_action :set_event
      before_action :authorize_event

      def show
        entries = TravelCalendar::JourneyCache.fetch(@event, include_addresses: include_addresses?)

        render json: {
          eventTimezone: event_timezone,
          dates: entries.filter_map { |entry| entry[:agenda_date]&.iso8601 }.uniq,
          entries: entries.map { |entry| serialize_entry(entry) },
          counts: serialize_counts(entries)
        }
      end

      private

      def set_event
        @event = Event.find(params[:event_id])
      end

      def authorize_event
        if api_key_request?
          require_api_key_event_scope!(@event)
        else
          authorize @event, :view_participants?
        end
      end

      # No current_user means an event or series API key, which keeps the full
      # payload.
      def include_addresses?
        current_user.nil? || current_user.can_view_participant_pii?(@event)
      end

      def event_timezone
        @event.effective_timezone_identifier
      end

      def serialize_entry(entry)
        {
          id: entry[:id],
          participantId: entry[:participant_id],
          participantEventId: entry[:participant_event_id],
          participantName: entry[:participant_name],
          participantPreferredName: entry[:participant_preferred_name],
          direction: entry[:direction],
          mode: entry[:mode],
          primaryTimeAt: entry[:primary_time_at]&.in_time_zone(@event.event_time_zone)&.iso8601,
          agendaDate: entry[:agenda_date]&.iso8601,
          route: entry[:route],
          reference: entry[:reference],
          details: entry[:details],
          pickupState: entry[:pickup_state]&.to_s,
          isUnaccompaniedMinor: entry[:is_unaccompanied_minor],
          groups: entry[:groups]
        }
      end

      def serialize_counts(entries)
        {
          total: entries.size,
          inbound: entries.count { |entry| entry[:direction] == "inbound" },
          outbound: entries.count { |entry| entry[:direction] == "outbound" },
          scheduled: entries.count { |entry| entry[:agenda_date].present? },
          unscheduled: entries.count { |entry| entry[:agenda_date].nil? },
          awaitingPickup: entries.count { |entry| entry[:pickup_state] == :awaiting_pickup },
          collected: entries.count { |entry| entry[:pickup_state] == :collected },
          checkedIn: entries.count { |entry| entry[:pickup_state] == :checked_in },
          pickupNotNeeded: entries.count { |entry| entry[:pickup_state] == :pickup_not_needed }
        }
      end
    end
  end
end
