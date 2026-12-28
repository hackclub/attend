module Support
  # What someone answering a support ticket needs to know about a person, as
  # JSON. Health and safeguarding answers stay in Attend: this only says
  # whether they're on file, with a link for those allowed to open them.
  class PersonSummary
    # The registrations someone is likely asking about come first.
    MAX_REGISTRATIONS = 10

    REGISTRATION_PRELOADS = [
      :event, :participant, :travels, :accommodation, :medical, :dietary, :accessibility, :safeguarding_info,
      :emergency_contacts, :groups,
      { consents: :custom_document, guardian_participant_events: [ :guardian, :emergency_contacts ],
        travel_inbound: :travel_legs, travel_outbound: :travel_legs,
        room_assignments: { room: :rooming_context }, scans: :scan_context }
    ].freeze

    delegate :event_admin_url, :registration_url, to: AttendUrls

    attr_reader :person

    def initialize(person, matched_by: [])
      @person = person
      @matched_by = matched_by
    end

    # Everyone whose details are in here: a participant's card has their
    # guardians on it, and a guardian's card their children and the other
    # guardians.
    def people
      [ person, *registrations.flat_map { |registration| [ registration.participant, *registration.guardian_participant_events.map(&:guardian) ] } ].uniq
    end

    def as_json(*)
      details = case person
      when Participant then participant_json(person).merge(registrations_json)
      when Guardian then guardian_person_json.merge(registrations_json)
      when User then organizer_json
      end

      details.merge(matched_by: matched_by)
    end

    private

    attr_reader :matched_by

    def participant_json(participant)
      {
        type: "participant",
        id: participant.id,
        name: participant.full_name,
        preferred_name: participant.preferred_name.presence,
        pronouns: participant.pronouns.presence,
        **contact_json(participant),
        age: age(participant),
        country: participant.country_of_residence.presence,
        slack_id: participant.user&.verified_slack_id
      }
    end

    def guardian_person_json
      {
        type: "guardian",
        id: person.id,
        name: person.full_name,
        **contact_json(person),
        country: person.country.presence,
        slack_id: person.user&.verified_slack_id
      }
    end

    def organizer_json
      {
        type: "organizer",
        id: person.id,
        name: person.name,
        email: person.email,
        slack_id: person.verified_slack_id,
        global_admin: person.global_admin?,
        events: Event.admin_help_events_for(person).order(:starts_at).limit(MAX_REGISTRATIONS).map { |event| event_json(event) }
      }
    end

    def contact_json(record)
      {
        email: record.email,
        email_undeliverable: record.email_undeliverable?,
        phone: record.phone.presence
      }
    end

    def age(participant)
      return if participant.date_of_birth.nil?

      today = Date.current
      years = today.year - participant.date_of_birth.year
      today < participant.date_of_birth + years.years ? years - 1 : years
    end

    def registrations_json
      { registrations: registrations.map { |registration| registration_json(registration) }, registrations_total: registration_ids.size }
    end

    def registrations
      @registrations ||= begin
        ids = registration_ids.first(MAX_REGISTRATIONS)
        ParticipantEvent.where(id: ids).preload(*REGISTRATION_PRELOADS).in_order_of(:id, ids).to_a
      end
    end

    # Coming events first, the nearest one on top, then past ones, the latest
    # on top. Events without dates are still being set up, so they're coming.
    def registration_ids
      @registration_ids ||= if person.is_a?(User)
        []
      else
        person.participant_events.joins(:event).pluck("participant_events.id", "events.starts_at", "events.ends_at").uniq.sort_by do |_id, starts_at, ends_at|
          past = (ends_at || starts_at)&.past?
          past ? [ 1, -starts_at.to_f ] : [ 0, starts_at&.to_f || Float::INFINITY ]
        end.map(&:first)
      end
    end

    def registration_json(registration)
      requirements = registration.registration_requirements

      {
        id: registration.id,
        url: registration_url(registration),
        event: event_json(registration.event),
        # Whose registration it is, on a guardian's card.
        participant: (participant_json(registration.participant) if person.is_a?(Guardian)),
        status: registration.status,
        status_label: registration.display_status,
        waiting_on: (requirements.waiting_on unless registration.inactive?),
        requirements: requirements.all.map { |item| { key: item.key, owner: item.owner, met: item.met? } },
        registered_at: registration.created_at.iso8601,
        completed_at: registration.onboarding_completed_at&.iso8601,
        checked_in_at: registration.check_in_time&.iso8601,
        groups: registration.groups.map(&:name),
        guardians: registration.guardian_participant_events.map { |link| guardian_json(link) },
        consents: registration.consents.map { |consent| consent_json(consent) },
        consents_url: registration_url(registration, page: :consents),
        travel: travel_json(registration),
        accommodation: accommodation_json(registration),
        visa_letter_status: registration.visa_letter_application&.status,
        on_file: on_file_json(registration)
      }.compact
    end

    def event_json(event)
      {
        id: event.id,
        name: event.name,
        slug: event.slug,
        starts_at: event.local_starts_at&.iso8601,
        ends_at: event.local_ends_at&.iso8601,
        url: event_admin_url(event)
      }
    end

    def guardian_json(link)
      guardian = link.guardian

      {
        id: guardian.id,
        name: guardian.full_name,
        relationship: link.relationship.presence,
        is_primary: link.is_primary_guardian || false,
        **contact_json(guardian),
        phone: link.phone_override.presence || guardian.phone.presence,
        status: link.status,
        invite_sent_at: link.invite_token_sent_at&.iso8601,
        completed_at: link.completed_at&.iso8601
      }
    end

    def consent_json(consent)
      {
        name: consent.display_name,
        status: consent.status,
        pending_on: consent.pending_on,
        guardian_signed_at: consent.guardian_signed_at&.iso8601,
        participant_signed_at: consent.participant_signed_at&.iso8601,
        signed_at: consent.signed_at&.iso8601
      }
    end

    def travel_json(registration)
      return unless registration.event.travel_enabled? || registration.travels.any?

      {
        url: registration_url(registration, page: :travel),
        unaccompanied_minor: registration.um_status,
        inbound: journey_json(registration.travel_inbound),
        outbound: journey_json(registration.travel_outbound)
      }
    end

    # Like the event's own, these times carry the offset of the place they
    # belong to, so a client can show them as they are.
    def journey_json(travel)
      return if travel.nil?

      {
        mode: travel.mode,
        # Where a car sets off from is somebody's home.
        route: (travel.calendar_route unless travel.car?),
        reference: travel.calendar_reference,
        departs_at: travel.local_first_departure_time&.iso8601,
        arrives_at: (travel.local_last_arrival_time || travel.expected_arrival_time)&.iso8601,
        visa_status: (travel.visa_status if travel.visa_required)
      }
    end

    def accommodation_json(registration)
      accommodation = registration.accommodation
      return unless registration.event.accommodation_enabled? || accommodation

      {
        url: registration_url(registration, page: :accommodation),
        room: registration.room_summary,
        check_in_date: accommodation&.check_in_date&.iso8601,
        check_out_date: accommodation&.check_out_date&.iso8601
      }
    end

    def on_file_json(registration)
      {
        medical: { present: [ registration.medical, registration.dietary, registration.accessibility ].any?, url: registration_url(registration, page: :medical) },
        safeguarding: { present: registration.safeguarding_info.present?, url: registration_url(registration, page: :safeguarding) }
      }
    end
  end
end
