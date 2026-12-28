class ParticipantEventsToolbox < ApplicationToolbox
  include ToolInput
  include TypedText
  include TravelLegDateMerging

  # A participant_event is one person's registration for one event. This is where
  # status, check-in, travel, accommodation, and medical data all hang.

  tool "List registrations for an event, optionally filtered by status.",
    access: :read, scope: "participants:read" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
    param :status, :string, "Filter by status",
      enum: %w[invited in_progress awaiting_guardian complete withdrawn rejected], optional: true
    param :limit, :integer, "Max results (default 50, max 200)", optional: true, default: 50
    param :offset, :integer, "Skip this many: pass the last response's next_offset for the next page", optional: true, default: 0
  end
  def index
    require_event!
    authorize! current_event, :view_participants?
    check_choice!(params, :status, ParticipantEvent.statuses.keys)
    # scans/scan_context feed the checked_in flag on every serialized row.
    scope = current_event.participant_events.includes(:participant, scans: :scan_context)
    scope = scope.where(status: params[:status]) if params[:status].present?
    registrations, paging = paginate(scope.order(:created_at), max: 200)
    render json: {
      event: current_event.name,
      **paging,
      registrations: registrations.map { |pe| serialize_registration(pe) }
    }
  end

  tool "Show a registration's full state: profile, status, onboarding, guardians, and what data is on file.",
    access: :read, scope: "participants:read" do
    param :participant_event_id, :string, "ParticipantEvent ID"
  end
  def show
    load_participant_event!
    authorize! @participant_event, :show?
    pe = @participant_event
    render json: serialize_registration(pe).merge(
      onboarding_completed_at: pe.onboarding_completed_at,
      onboarding_step: pe.onboarding_step,
      checked_in_at: pe.check_in_time,
      freedom_waiver: freedom_waiver_state(pe),
      guardians: pe.guardian_participant_events.includes(:guardian).map { |gpe|
        { name: person_name(gpe.guardian&.full_name), primary: gpe.is_primary_guardian, status: gpe.status }
      },
      data_on_file: {
        travel_inbound: pe.travel_inbound.present?,
        travel_outbound: pe.travel_outbound.present?,
        accommodation: pe.accommodation.present?,
        medical: pe.medical.present?,
        dietary: pe.dietary.present?,
        accessibility: pe.accessibility.present?,
        safeguarding_info: pe.safeguarding_info.present?,
        consents: pe.consents.count
      }
    )
  end

  tool "Withdraw or reject a registration, or (with in_progress) undo either. No other status can be set: " \
       "it follows what the registration still needs, so fix the missing requirement instead.",
    access: :write, scope: "participants:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :status, :string, "withdrawn, rejected, or in_progress to reinstate",
      enum: ParticipantEvent::STAFF_SETTABLE_STATUSES
  end
  def set_status
    load_participant_event!
    # Not update?, which also admits the participant themselves. Rejecting or
    # un-rejecting is held to event admins on top.
    authorize! @participant_event, :staff_update?
    unless Pundit.policy!(current_user, @participant_event).change_status?(params[:status])
      halt error: "Only event admins can reject a registration or undo a rejection."
    end
    unless ParticipantEvent::STAFF_SETTABLE_STATUSES.include?(params[:status].to_s)
      halt error: "#{params[:status]} can't be set: a registration's status follows what it still needs."
    end
    @participant_event.set_by_staff!(params[:status], actor: current_user, metadata: { via: "mcp" })
    render json: serialize_registration(@participant_event)
  end

  tool "Check a participant in to the event (records a check-in scan, same as the scanner).",
    access: :write, scope: "participants:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
  end
  def check_in
    load_participant_event!
    event = @participant_event.event
    # The scanner's rule: any role on the event that isn't read-only.
    authorize! event, :update?

    scan_context = event.scan_contexts.find_by(checks_in: true)
    if scan_context.nil?
      halt error: "#{event.name} has no check-in scan context configured — add one under the event's scan contexts first."
    end

    if @participant_event.inactive?
      halt error: "This registration was #{@participant_event.status}, so it can't be checked in. Reinstate it first."
    end

    # Check-in is a scan, so this goes through the same path the scanners use:
    # first scan in the context mints an NFC badge token, and Scan's
    # after_create_commit puts it on the live scan feed.
    first_scan_in_context = @participant_event.scans.where(scan_context: scan_context).none?
    # @record makes the audit log point at the scan rather than guessing.
    @record = @participant_event.scans.create!(
      user: current_user,
      scan_context: scan_context,
      scanned_at: Time.current,
      source: "manual"
    )

    if first_scan_in_context
      @participant_event.ensure_nfc_badge_token! if event.nfc_badges_enabled?
    end

    TravelCalendar::JourneyCache.clear(event)

    # An earlier scan wins on time, so report what #show would.
    render json: serialize_registration(@participant_event).merge(
      checked_in_at: @participant_event.check_in_time,
      scan_context: scan_context.name
    )
  end

  tool "Show a participant's inbound and outbound travel: arrangement status, how they're travelling, and flight " \
       "legs with the leg_ids participant_events_update_travel needs. Times ending _local are what the ticket " \
       "says, in the time zone given beside them; the others are UTC. The pickup address (origin_address) is left out if " \
       "your role can't see addresses.",
    access: :read, scope: "participants:read" do
    param :participant_event_id, :string, "ParticipantEvent ID"
  end
  def travel
    load_participant_event!
    authorize! @participant_event, :view_travel?
    render json: {
      participant_event_id: @participant_event.id,
      url: registration_url(@participant_event, page: :travel),
      travel_enabled: @participant_event.event.travel_enabled?,
      # Whether staff have verified the airline's unaccompanied minor service.
      unaccompanied_minor_review: @participant_event.um_status,
      travel: @participant_event.travels.includes(:travel_legs).map { |t| serialize_travel(t) }
    }
  end

  TRAVEL_TIMES = %i[departure_time arrival_time expected_arrival_time].freeze
  TRAVEL_FIELDS = (%i[
    arrangement_status mode carrier flight_number departure_city arrival_city visa_status is_unaccompanied_minor
    train_departure_station train_arrival_station bus_departure_location bus_arrival_location
    origin_address other_details notes
  ] + TRAVEL_TIMES).freeze
  LEG_TIMES = %i[departure_time arrival_time].freeze
  LEG_FIELDS = %i[
    position flight_code confirmation_code departure_airport departure_time departure_time_zone
    arrival_airport arrival_time arrival_time_zone
  ].freeze

  tool "Change one direction of a participant's travel, creating it if there is none. Read it with " \
       "participant_events_travel first. Only what you pass changes; an empty string clears a text field, a time, mode or " \
       "visa_status. A local time the clocks skip is refused, and one they repeat needs its offset. Flight legs: an entry with a leg_id edits that leg, one without adds a leg, remove: true deletes it, and " \
       "legs you don't list stay as they are. A confirmed journey must be complete: a flight for plane; stations and the " \
       "arrival (inbound) or departure (outbound) time for train; both locations and times for bus; the address and " \
       "expected_arrival_time (inbound) or departure_time (outbound) for car; other_details for other. Emails nobody.",
    access: :write, scope: "participants:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :direction, :string, "inbound (to the event) or outbound (home)", enum: Travel.directions.keys
    param :arrangement_status, :string, "How settled it is", enum: Travel.arrangement_statuses.keys, optional: true
    param :mode, :string, "How they're travelling; required once provisional or confirmed", enum: Travel.modes.keys, optional: true
    param :is_unaccompanied_minor, :boolean, "Booked on the airline's paid unaccompanied minor service", optional: true
    param :departure_time, :string, "Train, bus or car departure, YYYY-MM-DDTHH:MM in the event's time zone. Flights use legs", optional: true
    param :arrival_time, :string, "Train or bus arrival, YYYY-MM-DDTHH:MM in the event's time zone. Flights use legs", optional: true
    param :expected_arrival_time, :string, "Car arrival, YYYY-MM-DDTHH:MM in the event's time zone", optional: true
    param :carrier, :string, "Train or bus company, or airline", optional: true
    param :flight_number, :string, "Older single flight number. Prefer legs", optional: true
    param :departure_city, :string, "Departure city", optional: true
    param :arrival_city, :string, "Arrival city", optional: true
    param :train_departure_station, :string, "Train departure station", optional: true
    param :train_arrival_station, :string, "Train arrival station", optional: true
    param :bus_departure_location, :string, "Bus departure location", optional: true
    param :bus_arrival_location, :string, "Bus arrival location", optional: true
    param :origin_address, :string, "Car: the address they travel from (inbound) or to (outbound). Needs a role that can see addresses", optional: true
    param :other_details, :string, "Details, when mode is other", optional: true
    param :visa_status, :string, "Visa status", enum: Travel.visa_statuses.keys, optional: true
    param :notes, :string, "Notes", optional: true
    param :legs, [ :object ], "Flight legs to add, edit or remove (mode plane)", optional: true do
      param :leg_id, :string, "Leg to edit or remove, from participant_events_travel. Leave out to add a leg", optional: true
      param :remove, :boolean, "Delete this leg", optional: true
      param :flight_code, :string, "Flight code, e.g. LH1234", optional: true
      param :departure_airport, :string, "3-letter IATA or 4-letter ICAO code", optional: true
      param :arrival_airport, :string, "3-letter IATA or 4-letter ICAO code", optional: true
      param :departure_time, :string, "YYYY-MM-DDTHH:MM, local time at the departure airport as printed on the ticket", optional: true
      param :arrival_time, :string, "YYYY-MM-DDTHH:MM, local time at the arrival airport as printed on the ticket", optional: true
      param :departure_time_zone, :string, "IANA zone, e.g. Europe/Vienna. Only needed when Attend doesn't know the airport's", optional: true
      param :arrival_time_zone, :string, "IANA zone. Only needed when Attend doesn't know the airport's", optional: true
      param :confirmation_code, :string, "Booking reference", optional: true
      param :position, :integer, "Order in the journey, from 0. New legs go last by default", optional: true
    end
  end
  def update_travel
    load_participant_event!
    authorize! @participant_event, :update_travel?
    halt error: "direction must be inbound or outbound." unless Travel.directions.key?(params[:direction].to_s)

    attributes = travel_attributes!
    legs = legs_param!
    require_changes!(attributes.merge(legs.any? ? { legs: legs } : {}))

    # A local, not @travel: this writes its own audit row, because a change to
    # the legs alone leaves nothing on the travel for audit_write! to find.
    association = :"travel_#{params[:direction]}"
    travel = @participant_event.public_send(association) ||
      @participant_event.public_send(:"build_#{association}", direction: params[:direction])
    refuse_shifting_old_times!(travel, attributes)
    legs_before = travel.travel_legs.map { |leg| audited_leg(leg) }

    travel.assign_attributes(attributes)
    travel.assign_attributes(leg_changes!(travel, legs)) if legs.any?

    Travel.transaction do
      travel.save!
      audit_travel_update!(travel, legs_before)
    end

    render json: {
      participant_event_id: @participant_event.id,
      url: registration_url(@participant_event, page: :travel),
      travel_enabled: @participant_event.event.travel_enabled?,
      travel: serialize_travel(travel)
    }
  end

  tool "Show a participant's accommodation: dates, gender and roommate wishes, and notes. assigned_room is a free-text " \
       "note, not their room: rooming_overview has the real room assignments.",
    access: :read, scope: "participants:read" do
    param :participant_event_id, :string, "ParticipantEvent ID"
  end
  def accommodation
    load_participant_event!
    authorize! @participant_event, :view_accommodation?
    render json: { accommodation: @participant_event.accommodation&.then { |a| serialize_accommodation(a) } }
  end

  ACCOMMODATION_FIELDS = %i[
    check_in_date check_out_date gender_identity gender_identity_other preferred_roommate_genders
    roommate_preferences roommate_exclusions accessibility_needs notes rooming_exempt
  ].freeze

  tool "Change a participant's accommodation details, creating them if there are none. Only what you pass changes; " \
       "an empty string clears a text field, a date or gender_identity, and an empty list clears " \
       "preferred_roommate_genders. rooming_exempt can only be true or false. This doesn't put anyone in a room: use " \
       "rooming_assign for that. Refused when accommodation is off for the event. Emails nobody.",
    access: :write, scope: "participants:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :check_in_date, :string, "YYYY-MM-DD", optional: true
    param :check_out_date, :string, "YYYY-MM-DD, after check-in", optional: true
    param :gender_identity, :string, "The participant's own answer, used to match roommates. Never guess it",
      enum: Accommodation::GENDER_IDENTITIES.values, optional: true
    param :gender_identity_other, :string, "In their words, when gender_identity is other", optional: true
    param :preferred_roommate_genders, [ :string ],
      "Genders they'd share with; replaces the whole list. Any of: #{Accommodation::ROOMMATE_GENDER_OPTIONS.values.join(", ")}", optional: true
    param :roommate_preferences, :string, "Names of people they'd like to room with", optional: true
    param :roommate_exclusions, :string, "People they must not be roomed with", optional: true
    param :accessibility_needs, :string, "Accessibility needs for the room", optional: true
    param :rooming_exempt, :boolean, "They don't need a room, e.g. they're staying at home", optional: true
    param :notes, :string, "Admin notes", optional: true
  end
  def update_accommodation
    load_participant_event!
    authorize! @participant_event, :update_accommodation?
    halt error: "Accommodation is disabled for this event." unless @participant_event.event.accommodation_enabled?

    attributes = passed(*ACCOMMODATION_FIELDS)
    require_changes!(attributes)
    check_booleans!(attributes, Accommodation)
    check_choice!(attributes, :gender_identity, Accommodation::GENDER_IDENTITIES.values)
    check_roommate_genders!(attributes[:preferred_roommate_genders])
    %i[check_in_date check_out_date].each { |name| check_date!(attributes, name) }

    accommodation = @participant_event.accommodation || @participant_event.build_accommodation
    accommodation.assign_attributes(attributes)
    refuse_backwards_stay!(accommodation)
    save_audited!(accommodation)

    render json: { accommodation: serialize_accommodation(accommodation) }
  end

  # --- Guardians -------------------------------------------------------------
  # The same operations as the guardian card on the admin participant page.
  # Guardian contact details are PII, so these need a role on the event that can
  # see it.

  tool "List a registration's guardians with their contact details and invite state.",
    access: :read, scope: "participants:read" do
    param :participant_event_id, :string, "ParticipantEvent ID"
  end
  def guardians
    load_participant_event!
    authorize! @participant_event, :show?
    require_pii_access!("see guardian contact details")

    render json: {
      participant_event_id: @participant_event.id,
      requires_guardian: @participant_event.requires_guardian?,
      guardian_invites_locked: @participant_event.event.guardian_invites_locked?,
      guardians: @participant_event.guardian_participant_events.includes(:guardian).map { |gpe| serialize_guardian_link(gpe) }
    }
  end

  tool "Correct a guardian's name, email or phone (e.g. a mistyped address). If the email changes " \
       "and the guardian hasn't finished, their next invite is a fresh one. Sends the guardian nothing at the new " \
       "address — follow with participant_events_resend_guardian_invite — but a changed email or phone is " \
       "reported to the old address. A guardian who is also linked to a registration " \
       "at another event can only be changed by someone who is an admin there too.",
    access: :write, scope: "participants:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :guardian_participant_event_id, :string, "Guardian link ID, from participant_events_guardians"
    param :email, :string, "New email", optional: true
    param :legal_first_name, :string, "Legal first name", optional: true
    param :legal_last_name, :string, "Legal last name", optional: true
    param :phone, :string, "Phone number (E.164)", optional: true
  end
  def update_guardian
    load_participant_event!
    attributes = params.permit(:email, :legal_first_name, :legal_last_name, :phone).to_h.compact_blank

    # Guardians::Update holds this to manage_guardians? and PII access, refuses
    # a phone that is also the participant's (the email check lives on the
    # model), and revokes the invite link when the email changes.
    gpe = operation_value!(
      Guardians::Update.call(operation_context,
        participant_event: @participant_event,
        guardian_participant_event: params[:guardian_participant_event_id],
        attributes: attributes,
        within: permitted_event_ids),
      nothing_to_update: "Pass at least one of email, legal_first_name, legal_last_name, phone."
    )

    # A guardian row is shared by every registration it's linked to (siblings),
    # so say so rather than silently changing their details too.
    other_registrations = gpe.guardian.guardian_participant_events.where.not(id: gpe.id).count

    render json: {
      guardian: serialize_guardian_link(gpe.reload),
      also_linked_to_other_registrations: other_registrations,
      next_step: "Call participant_events_resend_guardian_invite to email the guardian."
    }
  end

  tool "Email a guardian their portal invite again (sends a real email). The link sent before stops working.",
    access: :write, scope: "participants:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :guardian_participant_event_id, :string, "Guardian link ID, from participant_events_guardians"
  end
  def resend_guardian_invite
    load_participant_event!

    gpe = operation_value!(
      Guardians::ResendInvite.call(operation_context,
        participant_event: @participant_event,
        guardian_participant_event: params[:guardian_participant_event_id]),
      email_undeliverable: "The guardian's email is bouncing — correct it with participant_events_update_guardian first."
    )

    render json: { sent: true, to: gpe.guardian.email, guardian: serialize_guardian_link(gpe) }
  end

  tool "Replace a guardian with a DIFFERENT person (global admins only). Removes the old guardian from the " \
       "registration, resets every guardian-signed waiver and document for the new guardian to sign, moves " \
       "emergency contacts across, and emails the new guardian their portal invite once the registration is " \
       "waiting on them. Can't be undone. To fix a typo in the same person's details, use " \
       "participant_events_update_guardian instead, which keeps their signatures.",
    access: :write, scope: "participants:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :guardian_participant_event_id, :string, "Guardian link ID being replaced, from participant_events_guardians"
    param :legal_first_name, :string, "New guardian's legal first name"
    param :legal_last_name, :string, "New guardian's legal last name"
    param :email, :string, "New guardian's email"
    param :phone, :string, "New guardian's phone number (E.164)", optional: true
    param :relationship, :string, "Relationship to the participant, e.g. Parent", optional: true
  end
  def replace_guardian
    load_participant_event!

    outcome = operation_value!(
      Guardians::Replace.call(operation_context,
        participant_event: @participant_event,
        guardian_participant_event: params[:guardian_participant_event_id],
        attributes: params.permit(:legal_first_name, :legal_last_name, :email, :phone, :relationship).to_h)
    )

    render json: {
      guardian: serialize_guardian_link(outcome.link.reload),
      invited: outcome.invited?,
      reset_consents: outcome.reset_consents.map { |consent| serialize_consent(consent.reload) },
      note: replacement_invite_note(outcome)
    }
  end

  # --- Consents / waivers ----------------------------------------------------

  tool "List a registration's consents and waivers with their signing state (who it's pending on, " \
       "failure reason, signed timestamps).",
    access: :read, scope: "participants:read" do
    param :participant_event_id, :string, "ParticipantEvent ID"
  end
  def consents
    load_participant_event!
    authorize! @participant_event, :show?

    render json: {
      participant_event_id: @participant_event.id,
      consents_url: registration_url(@participant_event, page: :consents),
      consents: @participant_event.consents.includes(:custom_document).map { |c| serialize_consent(c) }
    }
  end

  tool "Re-issue a registration's waiver or freedom waiver: discards the current DocuSeal submission " \
       "(including any signature or delegation), reopens the guardian portal, and emails whoever signs " \
       "(guardian for minors, participant otherwise). Sends a real email.",
    access: :write, scope: "participants:write" do
    param :participant_event_id, :string, "ParticipantEvent ID"
    param :waiver_type, :string, "Which waiver", enum: %w[waiver freedom_waiver]
  end
  def reset_waiver
    load_participant_event!
    authorize! @participant_event, :reset_waiver?

    waiver_type = params[:waiver_type].to_s
    halt error: "waiver_type must be waiver or freedom_waiver." unless %w[waiver freedom_waiver].include?(waiver_type)

    @consent = @participant_event.consents.find_by(consent_type: waiver_type)
    halt error: "No #{waiver_type.humanize.downcase} found on this registration." if @consent.nil?

    # Same steps as Admin::ParticipantsController#reset_waiver / #reset_freedom_waiver.
    # No reload before rendering: the audit log reads @consent.previous_changes.
    @consent.reset_for_reissue!
    @participant_event.reopen_guardian_portal_access! if @participant_event.requires_guardian?
    emailed = send_waiver_reset_email(waiver_type.to_sym)

    render json: {
      consent: serialize_consent(@consent),
      emailed: emailed,
      note: "A new document is generated when they next open the portal."
    }
  end

  private

  # The travel fields the caller passed, checked. Roles that can't read the
  # pickup address can't write it either; saying so beats dropping it quietly.
  def travel_attributes!
    attributes = passed(*TRAVEL_FIELDS)
    hidden = SensitiveFields.restricted_names(Travel).map(&:to_sym) & attributes.keys
    if hidden.any? && !view_registration_pii?(@participant_event)
      halt error: "Your role can't see or change #{hidden.to_sentence}."
    end

    check_booleans!(attributes, Travel)
    # The model reads a blank as unknown, which the caller should say.
    halt error: "arrangement_status can't be blank. Use unknown." if attributes[:arrangement_status]&.blank?
    check_choice!(attributes, :arrangement_status, Travel.arrangement_statuses.keys)
    check_choice!(attributes, :mode, Travel.modes.keys)
    check_choice!(attributes, :visa_status, Travel.visa_statuses.keys)
    TRAVEL_TIMES.each do |name|
      check_time!(attributes, name)
      check_local_time!(name, attributes[name], @participant_event.event.event_time_zone)
    end
    attributes
  end

  def legs_param!
    legs = params[:legs]
    return [] if legs.nil?

    halt error: "legs must be a list of objects." unless legs.is_a?(Array) && legs.all?(Hash)
    legs
  end

  # Journeys saved before Attend kept their time zone hold the typed time as if
  # it were UTC. Changing one of those times moves the rest of them onto the
  # event's clock (see EventLocalTimes), so they all have to be given again.
  # An offset time equal to the stored one counts as not given: the model
  # doesn't see it as a change, and would move it.
  def refuse_shifting_old_times!(travel, attributes)
    return if travel.new_record? || travel.times_in_event_zone?

    on_file = TRAVEL_TIMES.select { |name| travel[name] }
    kept = on_file.select { |name| !attributes.key?(name) || same_instant?(attributes[name], travel[name]) }
    changed = TRAVEL_TIMES.select { |name| attributes.key?(name) } - kept
    changed.reject! { |name| attributes[name].blank? && travel[name].nil? }
    return if kept.empty? || changed.empty?

    stored = kept.map { |name| "#{name} (now #{travel.local_time_field_value(name)})" }
    halt error: "This journey was saved before Attend kept time zones, so changing one time would move the others. " \
                "Pass #{stored.to_sentence} as well, as local times without an offset."
  end

  def same_instant?(value, stored)
    value.to_s.match?(OFFSET_TIME) && DateTime.parse(value.to_s).to_time == stored
  end

  # A single name on its own, or a blank in the list, would be quietly wrapped or
  # dropped.
  def check_roommate_genders!(genders)
    return if genders.nil?

    options = Accommodation::ROOMMATE_GENDER_OPTIONS.values
    return if genders.is_a?(Array) && (genders - options).empty?

    halt error: "preferred_roommate_genders must be a list of any of #{options.join(", ")}."
  end

  # The legs param as the nested attributes the admin travel form submits,
  # with its times read the same way.
  def leg_changes!(travel, legs)
    removals = legs.map { |entry| read_boolean!(:remove, entry[:remove]) }
    unless travel.plane? || removals.all?
      halt error: "Flight legs only apply when mode is plane."
    end

    listed = legs.filter_map { |entry| entry[:leg_id].presence }
    halt error: "The same leg_id is listed twice." if listed.uniq.size != listed.size

    next_position = (travel.travel_legs.map(&:position).max || -1) + 1
    changes = legs.zip(removals).map do |entry, remove|
      if entry[:leg_id].blank?
        halt error: "remove needs a leg_id." if remove
        new_leg_attributes!(entry, next_position).tap { next_position += 1 }
      else
        leg = travel.travel_legs.find { |candidate| candidate.id == entry[:leg_id] }
        halt error: "No leg #{entry[:leg_id]} on this participant's #{travel.direction} travel." if leg.nil?
        remove ? { id: leg.id, _destroy: true } : edited_leg_attributes!(leg, entry)
      end
    end

    changes.each { |change| check_leg_times!(change) }
    nested = { travel_legs_attributes: changes.each_with_index.to_h { |change, index| [ index.to_s, change ] } }
    normalize_leg_times!(nested)
    nested
  end

  def new_leg_attributes!(entry, position)
    attributes = checked_leg_attributes!(entry)
    # The model skips a leg with none of these instead of refusing it.
    if attributes.values_at(:flight_code, :departure_airport, :arrival_airport).all?(&:blank?)
      halt error: "A new leg needs flight_code, both airports and both times."
    end
    { position: position, **attributes }
  end

  # The form always sends a leg back whole, so a partial edit is filled in from
  # what's on file. An endpoint nobody touched keeps its exact moment. Where a
  # new airport or zone puts it on another clock but the time wasn't passed, the
  # time on the ticket stands and is read on that clock.
  def edited_leg_attributes!(leg, entry)
    attributes = checked_leg_attributes!(entry)

    %w[departure arrival].each do |endpoint|
      airport, time, zone = %w[airport time time_zone].map { |part| :"#{endpoint}_#{part}" }
      attributes[zone] = leg.time_zone_pick(endpoint) unless attributes.key?(zone)
      attributes[airport] = leg.public_send(airport) unless attributes.key?(airport)
      next if attributes.key?(time)

      stored = leg.public_send(:"local_#{endpoint}_time")
      new_zone = leg_zone(attributes, endpoint)
      moved = stored && new_zone && new_zone.tzinfo != stored.time_zone.tzinfo
      attributes[time] = moved ? stored.strftime("%Y-%m-%dT%H:%M:%S") : stored&.iso8601
    end

    { id: leg.id, **attributes }
  end

  # The zone normalize_leg_times! will read this endpoint's time in.
  def leg_zone(attributes, endpoint)
    ActiveSupport::TimeZone[attributes[:"#{endpoint}_time_zone"].presence.to_s] ||
      airport_time_zone(attributes[:"#{endpoint}_airport"])
  end

  def check_leg_times!(attributes)
    %w[departure arrival].each do |endpoint|
      name = :"#{endpoint}_time"
      check_local_time!(name, attributes[name], leg_zone(attributes, endpoint))
    end
  end

  def checked_leg_attributes!(entry)
    attributes = passed(*LEG_FIELDS, from: entry)
    check_position!(attributes, :position)
    LEG_TIMES.each { |name| check_time!(attributes, name) }
    %i[departure_time_zone arrival_time_zone].each do |name|
      next if attributes[name].blank? || ActiveSupport::TimeZone[attributes[name].to_s]

      halt error: "#{name} #{attributes[name].to_s.inspect} isn't a time zone Attend knows. Use an IANA name like Europe/Vienna."
    end
    %i[departure_airport arrival_airport].each do |name|
      attributes[name] = attributes[name].to_s.strip.upcase if attributes.key?(name)
    end
    attributes
  end

  def audit_travel_update!(travel, legs_before)
    changed = travel.previous_changes.except("created_at", "updated_at")
    travel.travel_legs.reset
    legs_after = travel.travel_legs.map { |leg| audited_leg(leg) }
    # Compared before the booking references are taken out, so swapping one for
    # another still counts as a change.
    changed["travel_legs"] = [ legs_before, legs_after ].map { |legs| without_booking_codes(legs) } if legs_before != legs_after
    return if changed.empty?

    codes_before = legs_before.to_h { |leg| leg.values_at("id", "confirmation_code") }
    recoded = legs_after.select { |leg| codes_before.key?(leg["id"]) && codes_before[leg["id"]] != leg["confirmation_code"] }
    log_change!(travel, changed, action: :update_travel,
      metadata: recoded.any? ? { confirmation_code_changed_on: recoded.map { |leg| leg["id"] } } : {})
  end

  def audited_leg(leg)
    leg.slice(:id, :position, :flight_code, :departure_airport, :arrival_airport, :departure_time, :departure_time_zone,
      :arrival_time, :arrival_time_zone, :confirmation_code)
  end

  # The booking reference opens the booking, so the log says only that there is
  # one.
  def without_booking_codes(legs)
    legs.map { |leg| leg.merge("confirmation_code" => leg["confirmation_code"].present? ? SensitiveFields::REDACTED : nil) }
  end

  # The admin form checks this in the browser.
  def refuse_backwards_stay!(accommodation)
    check_in, check_out = accommodation.check_in_date, accommodation.check_out_date
    return unless check_in && check_out && check_out <= check_in
    return unless accommodation.check_in_date_changed? || accommodation.check_out_date_changed?

    halt error: "check_out_date must be after check_in_date (#{check_in})."
  end

  def replacement_invite_note(outcome)
    if outcome.invited?
      "Portal invite emailed to the new guardian."
    elsif @participant_event.event.guardian_invites_locked?
      "Guardian invites are locked for this event; the new guardian is invited when they open."
    else
      "The new guardian is invited once the participant submits their registration."
    end
  end

  def load_participant_event!
    @participant_event = ParticipantEvent.includes(:event, :participant).find(params[:participant_event_id])
    # Several ParticipantEventPolicy checks compare against Current.event, the
    # way the admin UI scopes them.
    Current.event = @participant_event.event
  end

  def require_pii_access!(what)
    halt error: "Your role can't #{what}." unless view_registration_pii?(@participant_event)
  end

  def serialize_guardian_link(gpe)
    g = gpe.guardian
    {
      guardian_participant_event_id: gpe.id,
      name: person_name(g&.full_name),
      email: g&.email,
      phone: SensitiveFields.visible(Guardian, { phone: g&.phone }, pii: view_registration_pii?(gpe.participant_event))[:phone],
      relationship: gpe.relationship,
      primary: gpe.is_primary_guardian,
      status: gpe.status,
      invite_sent_at: gpe.invite_token_sent_at,
      email_undeliverable: g&.email_undeliverable? || false
    }
  end

  def serialize_consent(c)
    {
      consent_id: c.id,
      type: c.consent_type,
      name: c.display_name,
      status: c.status,
      pending_on: c.pending_on,
      failure_reason: c.failure_reason,
      sent_at: c.sent_at,
      participant_signed_at: c.participant_signed_at,
      guardian_signed_at: c.guardian_signed_at,
      signed_at: c.signed_at
    }
  end

  # Returns who was emailed, for the response.
  def send_waiver_reset_email(waiver_type)
    if @participant_event.requires_guardian?
      gpe = @consent.signing_guardian_participant_event
      return "nobody (no guardian on file)" unless gpe

      GuardianMailer.waiver_reset(guardian_participant_event: gpe, waiver_type: waiver_type).deliver_later
      "guardian"
    else
      ParticipantMailer.waiver_ready(participant_event: @participant_event).deliver_later
      "participant"
    end
  end

  def serialize_registration(pe)
    p = pe.participant
    {
      participant_event_id: pe.id,
      participant_id: pe.participant_id,
      name: participant_name(p),
      email: p.email,
      event: pe.event.name,
      event_slug: pe.event.slug,
      status: pe.status,
      checked_in: pe.check_in_time.present?,
      url: registration_url(pe),
      public_profile_url: public_profile_url(p)
    }
  end

  # Whether the freedom waiver was granted, which its consent can't say: a
  # guardian can sign one to refuse. Held to whoever the scanner shows it to.
  def freedom_waiver_state(pe)
    return "not_used" unless pe.event.freedom_waivers_enabled?

    info = pe.safeguarding_info
    visible = SafeguardingInfoPolicy.new(current_user, info || SafeguardingInfo.new(participant_event: pe)).show_full_details?
    return "hidden" unless visible

    info&.freedom_waiver_granted? ? "granted" : "not_granted"
  end

  def serialize_accommodation(a)
    without_typed_text(Accommodation, {
      participant_event_id: @participant_event.id,
      url: registration_url(@participant_event, page: :accommodation),
      venue_name: a.venue_name,
      check_in_date: a.check_in_date,
      check_out_date: a.check_out_date,
      room_type_preference: a.room_type_preference,
      gender_identity: a.gender_identity,
      gender_identity_other: a.gender_identity_other,
      gender_bucket: a.gender_bucket,
      preferred_roommate_genders: a.preferred_roommate_genders,
      roommate_preferences: a.roommate_preferences,
      roommate_exclusions: a.roommate_exclusions,
      assigned_room: a.assigned_room,
      rooming_exempt: a.rooming_exempt,
      accessibility_needs: a.accessibility_needs,
      notes: a.notes
    })
  end

  def serialize_travel(t)
    without_typed_text(Travel, {
      travel_id: t.id,
      direction: t.direction,
      arrangement_status: t.arrangement_status,
      mode: t.mode,
      carrier: t.carrier,
      flight_number: t.flight_number,
      departure_city: t.departure_city,
      arrival_city: t.arrival_city,
      train_departure_station: t.train_departure_station,
      train_arrival_station: t.train_arrival_station,
      bus_departure_location: t.bus_departure_location,
      bus_arrival_location: t.bus_arrival_location,
      **SensitiveFields.visible(Travel, { origin_address: t.origin_address }, pii: view_registration_pii?(@participant_event)),
      other_details: t.other_details,
      visa_status: t.visa_status,
      # For flights the real times live on the individual legs; first_departure_time
      # and last_arrival_time fall back to the legs, so these match what the UI shows
      # instead of the (usually empty) flat columns.
      departure_time: t.first_departure_time,
      arrival_time: t.last_arrival_time,
      expected_arrival_time: t.expected_arrival_time,
      # As the travel form shows them. Flights have these on each leg instead.
      **(t.plane? ? {} : {
        departure_time_local: t.local_time_field_value(:departure_time),
        arrival_time_local: t.local_time_field_value(:arrival_time),
        expected_arrival_time_local: t.local_time_field_value(:expected_arrival_time),
        time_zone: t.event_local_time_zone&.tzinfo&.name
      }),
      unaccompanied_minor: t.is_unaccompanied_minor,
      pickup_not_needed: t.pickup_dismissed?,
      notes: t.notes,
      legs: t.travel_legs.map { |l| serialize_travel_leg(l) }
    })
  end

  def serialize_travel_leg(l)
    departure = l.local_departure_time
    arrival = l.local_arrival_time
    {
      leg_id: l.id,
      position: l.position,
      flight_code: l.flight_code,
      confirmation_code: l.confirmation_code,
      departure_airport: l.departure_airport,
      arrival_airport: l.arrival_airport,
      departure_time: l.departure_time,
      arrival_time: l.arrival_time,
      departure_time_local: departure&.strftime(EventLocalTimes::FIELD_FORMAT),
      departure_time_zone: departure&.time_zone&.tzinfo&.name,
      arrival_time_local: arrival&.strftime(EventLocalTimes::FIELD_FORMAT),
      arrival_time_zone: arrival&.time_zone&.tzinfo&.name
    }
  end
end
