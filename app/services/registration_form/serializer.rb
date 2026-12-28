module RegistrationForm
  # A registration as the Registration API describes it. One place, so what a
  # section returns after a save is what a later read of it returns.
  class Serializer
    # The API's name for each wizard step.
    SECTION_KEYS = { Steps::EMERGENCY => "emergency_contacts" }.freeze
    TSHIRT_SIZES = %w[XS S M L XL XXL XXXL].freeze
    GUARDIAN_RELATIONSHIPS = [ "Parent", "Legal Guardian", "Grandparent", "Aunt/Uncle", "Sibling (18+)" ].freeze

    TRAVEL_FIELDS = %i[
      arrangement_status mode is_unaccompanied_minor notes visa_status
      train_departure_station train_arrival_station bus_departure_location bus_arrival_location
      origin_address other_details
    ].freeze
    TRAVEL_TIME_FIELDS = %i[departure_time arrival_time expected_arrival_time].freeze
    LEG_FIELDS = %i[flight_code departure_airport arrival_airport confirmation_code].freeze

    MEDICAL_FIELDS = %i[
      section_response allergies allergy_severity has_anaphylaxis_risk medical_conditions medications
      requires_refrigeration emergency_action_plan additional_notes
    ].freeze
    DIETARY_FIELDS = %i[
      section_response diet_type intolerances life_threatening_allergies cross_contamination_risk notes
    ].freeze
    ACCESSIBILITY_FIELDS = %i[
      section_response has_adhd has_dyslexia has_autism neurodivergent_notes uses_wheelchair step_free_required
      needs_large_print needs_captioning needs_sign_language other_needs mobility_needs sensory_needs
      communication_needs religious_practices distance_limitations unavailable_times light_sensitivity
      noise_sensitivity prayer_space_required requires_private_space strobe_sensitivity
    ].freeze
    HEALTH_FIELDS = { medical: MEDICAL_FIELDS, dietary: DIETARY_FIELDS, accessibility: ACCESSIBILITY_FIELDS }.freeze

    ACCOMMODATION_FIELDS = %i[gender_base is_transgender gender_identity_other roommate_preferences roommate_exclusions].freeze

    attr_reader :participant_event

    def initialize(participant_event, headshot_url: nil)
      @participant_event = participant_event
      @headshot_url = headshot_url
      @steps = Steps.new(participant_event)
    end

    def self.section_key(step) = SECTION_KEYS.fetch(step, step)

    # The sections this registration has, in order. Review isn't one: it is
    # the submit call.
    def section_keys
      (@steps.list - [ Steps::REVIEW ]).map { |step| self.class.section_key(step) }
    end

    def step_for(section_key)
      SECTION_KEYS.key(section_key) || section_key
    end

    def overview
      requirements = participant_event.registration_requirements
      inactive = participant_event.withdrawn? || participant_event.rejected?
      documents = Documents.new(participant_event)

      {
        id: participant_event.id,
        status: participant_event.status,
        submitted: @steps.submitted?,
        submitted_at: participant_event.code_of_conduct_accepted_at&.iso8601,
        waiting_on: (requirements.waiting_on&.to_s unless inactive),
        requires_guardian: participant_event.requires_guardian?,
        too_old: participant_event.too_old_for_event?,
        locked: @steps.locked?,
        can_submit: can_submit?,
        next_action: next_action(requirements, documents, inactive),
        event: event_summary,
        participant: {
          id: participant.id,
          email: participant.email,
          display_name: (participant.display_name unless participant.name_pending?)
        },
        identity_verification: identity_verification,
        sections: sections(documents),
        requirements: requirements.all.map { |r| { key: r.key, done: r.met?, waiting_on: r.owner.to_s } },
        blocking_requirement: (requirements.blocking&.key unless inactive),
        guardian: guardian_status,
        unaccompanied_minor: {
          declared: participant_event.unaccompanied_minor_declared?,
          status: participant_event.um_status,
          proof_uploaded: participant_event.um_proof.attached?
        }
      }
    end

    def sections(documents = Documents.new(participant_event))
      section_keys.map do |key|
        { key: key, complete: section_complete?(key, documents), editable: @steps.editable?(step_for(key)) }
      end
    end

    def section_complete?(key, documents = Documents.new(participant_event))
      case key
      when "profile"
        !participant.name_pending? && participant.date_of_birth.present? && participant.tshirt_size.present? &&
          !Participant.name_placeholder?(participant.legal_first_name) && !Participant.name_placeholder?(participant.legal_last_name)
      when "travel" then participant_event.travel_inbound.present? && participant_event.travel_outbound.present?
      when "accommodation" then participant_event.accommodation.present?
      when "health"
        participant_event.medical.present? && participant_event.dietary.present? && participant_event.accessibility.present?
      when "guardian" then participant_event.guardian_participant_events.any?
      when "emergency_contacts" then participant_event.emergency_contacts.any?
      when "accounts" then @steps.missing_required_accounts.empty?
      when "documents" then documents.all_signed?
      else false
      end
    end

    def can_submit?
      return false if @steps.submitted? || participant_event.withdrawn? || participant_event.rejected?
      return false if participant_event.too_old_for_event?
      return false if @steps.missing_required_accounts.any?
      return false if participant_event.requires_guardian? ? participant_event.guardian_participant_events.empty? : participant_event.emergency_contacts.empty?

      return false if Submission.new(participant_event, user: nil).outstanding_before_submit

      [ nil, "verified" ].include?(identity_status)
    end

    # nil when the event doesn't require it, or they've already submitted.
    def identity_verification
      return if identity_status.nil?

      { status: identity_status, url: HackClubAuth::Verification::VERIFY_URL }
    end

    # --- The event's form -------------------------------------------------

    def schema
      {
        event: event_summary.merge(
          support_email: event.support_email,
          venue_name: event.venue_name,
          location_city: event.location_city,
          location_country: event.location_country,
          notes: {
            registration: event.registration_note,
            address: event.address_note,
            tshirt: event.tshirt_note
          },
          branding: branding
        ),
        sections: section_keys,
        age: {
          # 19 or older on the event's last day can't attend.
          maximum_age_at_event_end: 18,
          # Under 18 on its first day needs a guardian.
          guardian_required_under: 18
        },
        options: {
          tshirt_size: TSHIRT_SIZES,
          engagement_preference: Participant.engagement_preferences.keys,
          travel_arrangement_status: ::Travel.arrangement_statuses.keys - [ "unknown" ],
          travel_mode: ::Travel.modes.keys,
          visa_status: ::Travel.visa_statuses.values,
          gender_base: ::Accommodation::GENDER_BASE.keys.map(&:to_s),
          preferred_roommate_genders: ::Accommodation::ROOMMATE_GENDER_OPTIONS.keys.map(&:to_s),
          diet_type: Dietary.diet_types.keys,
          health_section_response: %w[details nothing_to_add] + (event.hide_privacy_notes? ? [] : [ "private" ]),
          guardian_relationship: GUARDIAN_RELATIONSHIPS
        },
        code_of_conduct: {
          statement: "I have read and agree to abide by the Hack Club Code of Conduct and Safeguarding Policy.",
          code_of_conduct_url: "https://hackclub.com/conduct/",
          safeguarding_policy_url: "https://hackclub.com/safeguarding"
        },
        linked_accounts: {
          required: event.account_linking_step? ? event.required_account_providers.select { |p| AccountLinking.available?(p) } : []
        }
      }
    end

    # --- Sections ---------------------------------------------------------

    def profile
      form = Profile.new(participant_event)
      names = %i[legal_first_name legal_last_name].index_with do |field|
        value = participant.public_send(field)
        Participant.name_placeholder?(value) ? nil : value
      end

      {
        email: participant.email,
        **names,
        preferred_name: participant.preferred_name,
        date_of_birth: participant.date_of_birth&.iso8601,
        phone: participant.phone,
        pronouns: participant.pronouns,
        address_line_1: participant.address_line_1,
        address_line_2: participant.address_line_2,
        city: participant.city,
        state: participant.state,
        postal_code: participant.postal_code,
        country_of_residence: participant.country_of_residence,
        tshirt_size: participant.tshirt_size,
        engagement_preference: participant.engagement_preference,
        engagement_notes: participant.engagement_notes,
        headshot_url: @headshot_url,
        # Fields staff have to change, because a signature or another
        # registration already rests on them.
        locked_fields: form.locked_identity_fields.map(&:to_s)
      }
    end

    def travel
      {
        inbound: travel_direction(participant_event.travel_inbound),
        outbound: travel_direction(participant_event.travel_outbound)
      }
    end

    def accommodation
      record = participant_event.accommodation
      return nil unless record

      {
        gender_base: record.gender_base,
        is_transgender: record.is_transgender ? true : false,
        gender_identity_other: record.gender_identity_other,
        preferred_roommate_genders: record.preferred_roommate_genders,
        roommate_preferences: record.roommate_preferences,
        roommate_exclusions: record.roommate_exclusions
      }
    end

    def health
      HEALTH_FIELDS.to_h do |section, fields|
        record = participant_event.public_send(section)
        [ section, record && fields.index_with { |field| record.public_send(field) } ]
      end
    end

    def guardian
      link = participant_event.guardian_participant_events.includes(:guardian).first
      return nil unless link

      guardian = link.guardian
      {
        first_name: guardian.legal_first_name,
        last_name: guardian.legal_last_name,
        email: guardian.email,
        phone: guardian.phone,
        relationship: link.relationship
      }
    end

    def emergency_contacts
      participant_event.emergency_contacts.by_priority.map do |contact|
        {
          id: contact.id,
          name: contact.name,
          phone: contact.phone,
          email: contact.email,
          relationship: contact.relationship,
          priority: contact.priority
        }
      end
    end

    def documents
      form = Documents.new(participant_event)
      entries = form.entries

      {
        paused: form.paused?,
        needs_guardian_details: form.missing_guardian?,
        all_signed: form.all_signed?(entries),
        documents: entries.map do |entry|
          {
            id: entry.key,
            name: entry.name,
            kind: entry.custom_document ? "custom_document" : "waiver",
            description: entry.custom_document&.description,
            physical: entry.physical?,
            state: form.state_of(entry),
            participant_signed: entry.signed?,
            participant_signed_at: entry.consent&.participant_signed_at&.iso8601,
            # A minor's guardian signs too, from the guardian portal.
            fully_signed: entry.consent&.signed? || false
          }
        end,
        optional_documents: form.optional_documents.map do |document|
          {
            id: document.id,
            name: document.name,
            description: document.description,
            added: participant_event.opted_into_custom_document?(document),
            signed_by: document.signer_type
          }
        end
      }
    end

    private

    def participant = participant_event.participant
    def event = participant_event.event

    def event_summary
      {
        id: event.id,
        slug: event.slug,
        name: event.name,
        starts_at: event.starts_at&.iso8601,
        ends_at: event.ends_at&.iso8601,
        timezone: event.timezone_identifier
      }
    end

    # The series' registration branding, for a site that wants to match the
    # pages Attend still hosts (signing, the guardian portal).
    def branding
      theme = event.brand_theme
      return nil unless theme

      { colors: BrandTheme::REQUIRED_COLORS.index_with { |name| theme.public_send(name) }, tokens: theme.resolved_tokens }
    end

    def guardian_status
      return nil unless participant_event.requires_guardian?

      links = participant_event.guardian_participant_events
      {
        added: links.any?,
        invited: links.any? { |link| link.invite_token_sent_at.present? },
        invited_at: links.filter_map(&:invite_token_sent_at).min&.iso8601,
        completed: links.any? && links.all?(&:completed?)
      }
    end

    def next_action(requirements, documents, inactive)
      return "none" if inactive
      return "contact_staff" if participant_event.too_old_for_event?
      return "done" if participant_event.complete?

      unless @steps.submitted?
        incomplete = sections(documents).reject { |s| s[:complete] }.map { |s| s[:key] }
        return "complete_sections" if (incomplete - [ "documents" ]).any?
        return "sign_documents" if incomplete.include?("documents") && !documents.blocked?

        return "verify_identity" unless [ nil, "verified" ].include?(identity_status)

        return "submit"
      end

      return "complete_sections" if @steps.reopened_step
      return "sign_documents" if !documents.blocked? && !documents.all_signed?
      return "wait_for_guardian" if requirements.waiting_on == :guardian

      "wait"
    end

    # Asked once for each response: it can mean a call to Hack Club Auth.
    def identity_status
      return @identity_status if defined?(@identity_status)

      inactive = participant_event.withdrawn? || participant_event.rejected?
      @identity_status = inactive ? nil : @steps.identity_verification_status
    end

    def travel_direction(record)
      return nil unless record

      fields = TRAVEL_FIELDS.index_with { |field| record.public_send(field) }
      fields[:visa_status] = record.visa_status_before_type_cast
      TRAVEL_TIME_FIELDS.each { |field| fields[field] = record.local_time(field)&.iso8601 }
      fields[:legs] = record.travel_legs.sort_by { |leg| leg.position.to_i }.map do |leg|
        {
          id: leg.id,
          **LEG_FIELDS.index_with { |field| leg.public_send(field) },
          departure_time: leg.local_departure_time&.iso8601,
          departure_time_zone: leg.departure_time_zone,
          arrival_time: leg.local_arrival_time&.iso8601,
          arrival_time_zone: leg.arrival_time_zone
        }
      end
      fields
    end
  end
end
