module Admin
  class SearchController < BaseController
    def index
      query = params[:q].to_s.strip
      results = {}

      if query.present?
        results[:participants] = search_participants_fuzzy(query)
        results[:guardians] = search_guardians(query)
        results[:events] = search_events(query)
        results[:users] = search_users(query) if current_user.global_admin?
      end

      render json: results
    end

    private

    def search_participants_fuzzy(query)
      visible_events = current_user.participant_viewer_events
      scope = participants_at(visible_events)

      exact_matches = if (phone = phone_query_e164(query))
        # Not matching on a number the role can't see, as for guardians below.
        participants_at(contact_details_events).where(phone: phone).limit(10).to_a
      elsif (slack_id = slack_id_query(query))
        scope.where("UPPER(participants.slack_user_id) = ?", slack_id).limit(10).to_a
      else
        []
      end

      participants = scope.trigram_search_ranked(query).limit(10)

      participants = (exact_matches + participants.to_a).uniq(&:id).first(10)

      participants.flat_map do |p|
        p.participant_events.where(event: visible_events).includes(:event).map do |pe|
          next unless pe.event

          {
            id: pe.id,
            name: p.full_name,
            email: p.email,
            event_name: pe.event.name,
            url: admin_event_participant_path(pe.event, pe)
          }
        end
      end.compact.first(10)
    end

    def participants_at(events)
      return Participant.all if current_user.global_admin?

      Participant.where(id: ParticipantEvent.where(event_id: events.select(:id)).select(:participant_id))
    end

    # Parents and guardians by email or name, one row per child registration so
    # the result opens the participant they're attached to. Guardian contact
    # details are hidden from PII-restricted roles, so those events are left
    # out entirely rather than matching on an email the role can't see.
    def search_guardians(query)
      return [] if query.length < 3

      scope = GuardianParticipantEvent
        .joins(:guardian, :participant_event)
        .merge(Guardian.trigram_search(query))
      scope = scope.where(participant_events: { event_id: contact_details_events.select(:id) }) unless current_user.global_admin?

      scope
        .preload(:guardian, participant_event: [ :participant, :event ])
        .order(Arel.sql("#{Guardian.trigram_search_rank_sql(query)} DESC"), "guardians.email")
        .limit(10)
        .filter_map do |link|
          pe = link.participant_event
          next unless pe.event && pe.participant

          {
            id: link.id,
            name: link.guardian.full_name,
            email: link.guardian.email,
            participant_name: pe.participant.full_name,
            event_name: pe.event.name,
            url: admin_event_participant_path(pe.event, pe)
          }
        end
    end

    # The events whose participants this person sees with their contact details:
    # User#participant_viewer_events without those they're only PII-restricted on.
    def contact_details_events
      return Event.all if current_user.global_admin?

      roles = User::PARTICIPANT_VIEWER_ROLES - EventRoleAssignment::PII_RESTRICTED_ROLES
      Event.where(id: current_user.event_role_assignments.where(role: roles).select(:event_id))
           .or(Event.where(id: current_user.series_event_ids))
    end

    # `phone` is encrypted deterministically, so it can't be part of the
    # trigram search above — only an exact e164 match will hit.
    def phone_query_e164(query)
      return unless query.delete(" ().-").match?(/\A\+?\d{7,15}\z/)

      PhoneNormalizer.normalize(query)
    end

    def slack_id_query(query)
      upcased = query.upcase
      upcased if upcased.match?(/\A[UW][A-Z0-9]{6,12}\z/)
    end

    def search_events(query)
      scope = if current_user.global_admin?
        Event.all
      else
        # By id, not through the join, so two roles on one event list it once.
        Event.where(id: current_user.assigned_events.select(:id))
      end

      scope.trigram_search_ranked(query).limit(5).map do |e|
        {
          id: e.id,
          name: e.name,
          location: [ e.location_city, e.location_country ].compact.join(", "),
          url: select_admin_event_path(e)
        }
      end
    end

    def search_users(query)
      by_slack_id = User.where("UPPER(slack_user_id) = ?", query.upcase).limit(5).to_a
      users = (by_slack_id + User.trigram_search_ranked(query).limit(5).to_a).uniq(&:id).first(5)
      users.map do |u|
        {
          id: u.id,
          email: u.email,
          role: user_role_label(u),
          url: admin_user_path(u)
        }
      end
    end

    def user_role_label(user)
      if user.global_admin?
        "Global Admin"
      elsif user.event_role_assignments.exists?
        "Staff"
      end
    end
  end
end
