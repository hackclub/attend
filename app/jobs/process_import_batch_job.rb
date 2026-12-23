class ProcessImportBatchJob < ApplicationJob
  queue_as :default

  def perform(import_batch_id)
    @batch = ImportBatch.find(import_batch_id)
    @event = @batch.event
    @errors = []

    return if @batch.completed? || @batch.failed?

    begin
      import_participants
      record_invitations
      complete_batch
    rescue StandardError => e
      fail_batch(e)
    end
  end

  # Why import_row would fail this row, or nil when it should import. The
  # preview shows it before the import starts, so the rules live here, next to
  # the validations they predict. The two answers that take a query - whether
  # the address is banned, whether the parent is already this event's guardian - are
  # passed in, because the preview loads them for a whole file at once.
  def rejection_reason(row, event, banned:, known_guardian:)
    row = row.with_indifferent_access
    email = row[:email].to_s.downcase.strip
    return "Invalid email address" unless email.match?(URI::MailTo::EMAIL_REGEXP)

    missing = { legal_first_name: "first name", legal_last_name: "last name" }.select { |key, _| row[key].blank? }.values
    return "Missing #{missing.to_sentence}" if missing.any?

    return "Banned from events" if banned

    if ParticipantEvent.new(event: event, participant: Participant.new(date_of_birth: parse_date(row[:date_of_birth]))).too_old_for_event?
      return "19 or older during this event"
    end

    guardian_rejection_reason(row, known_guardian) || emergency_contact_rejection_reason(row)
  end

  private

  def guardian_rejection_reason(row, known_guardian)
    return if row[:parent_email].blank? || parent_email_matches_participant?(row)
    return if known_guardian

    parent_email = row[:parent_email].downcase.strip
    return "Invalid parent email" unless parent_email.match?(URI::MailTo::EMAIL_REGEXP)

    missing = { parent_first_name: "parent first name", parent_last_name: "parent last name" }.select { |key, _| row[key].blank? }.values
    "Missing #{missing.to_sentence}" if missing.any?
  end

  def emergency_contact_rejection_reason(row)
    return unless row[:emergency_first_name].present? && row[:emergency_phone].present?

    "Invalid emergency contact phone" unless PhoneNormalizer.normalize(row[:emergency_phone])
  end

  def import_participants
    @batch.update!(status: :importing)
    @batch.broadcast_progress

    @participants_to_invite = []

    @batch.rows_data.each_with_index do |row, index|
      row = row.with_indifferent_access
      next if row[:email].blank?

      begin
        result = import_row(row, index + 2)
        if result[:imported]
          @batch.increment!(:imported_count)
          @participants_to_invite << result[:participant] if result[:participant]
        else
          @batch.increment!(:skipped_count)
          add_error(index + 2, row[:email], result[:reason])
        end
      rescue StandardError => e
        @batch.increment!(:error_count)
        add_error(index + 2, row[:email], e.message)
        Rails.logger.error("[ProcessImportBatchJob] Row #{index + 2} error: #{e.message}")
      end

      @batch.broadcast_progress
    end
  end

  def import_row(row, row_number)
    email = row[:email]&.downcase&.strip
    return { imported: false, reason: "No email" } if email.blank?

    if @event.participants.where("LOWER(participants.email) = ?", email).exists?
      return { imported: false, reason: "Already registered for this event" }
    end

    participant = nil

    ActiveRecord::Base.transaction do
      participant = create_participant(row)
      participant_event = create_participant_event(participant)

      create_accommodation(participant_event, row)
      create_dietary(participant_event, row)
      create_medical(participant_event, row)
      create_guardian_and_emergency_contact(participant_event, row, row_number)
      create_travel(participant_event, row)
      apply_groups(participant_event, row, row_number)
    end

    { imported: true, participant: participant }
  end

  # Every imported participant gets an invitation on record. It is emailed
  # now when the batch asked for emails and the event isn't holding onboarding
  # invitations; otherwise it sits as held, visible on the pending invitations
  # tab, until the event's held invitations are sent.
  def record_invitations
    return if @participants_to_invite.empty?

    sending = @batch.send_invitations && !@event.onboarding_invites_held?

    if sending
      @batch.update!(status: :sending_invites)
      @batch.broadcast_progress
    end

    @participants_to_invite.each do |participant|
      begin
        Invitation.issue!(event: @event, email: participant.email, participant: participant, send: sending)
        @batch.increment!(:invites_sent_count) if sending
      rescue StandardError => e
        verb = sending ? "send" : "record"
        add_error(nil, participant.email, "Failed to #{verb} invitation: #{e.message}")
        Rails.logger.error("[ProcessImportBatchJob] Failed to #{verb} invitation for #{participant.email}: #{e.message}")
      end

      # The email itself goes out from its own MailDeliveryJob; there's
      # nothing here to pace, so don't hold a worker between enqueues.
      @batch.broadcast_progress if sending
    end
  end

  def complete_batch
    @batch.update!(status: :completed, completed_at: Time.current, rows_data: [])
    @batch.broadcast_progress
  end

  def fail_batch(error)
    Rails.logger.error("[ProcessImportBatchJob] Batch #{@batch.id} failed: #{error.message}\n#{error.backtrace.first(10).join("\n")}")
    add_error(nil, nil, "Import failed: #{error.message}")
    @batch.update!(status: :failed, completed_at: Time.current, rows_data: [])
    @batch.broadcast_progress
  end

  def add_error(row, email, message, increment_count: false)
    @batch.errors_data << { row: row, email: email, error: message }
    @batch.increment!(:error_count) if increment_count
    @batch.save!
  end

  # Always a new participant holding only what the row says, even when Attend
  # already knows the address (see Participant#take_over_registration!).
  def create_participant(row)
    attrs = {
      legal_first_name: row[:legal_first_name],
      legal_last_name: row[:legal_last_name],
      preferred_name: row[:preferred_name].presence,
      email: row[:email]&.downcase&.strip,
      pronouns: row[:pronouns].presence,
      phone: normalize_phone(row[:phone]),
      date_of_birth: parse_date(row[:date_of_birth]),
      address_line_1: row[:address_line_1].presence,
      address_line_2: row[:address_line_2].presence,
      city: row[:city].presence,
      state: row[:state].presence,
      postal_code: row[:postal_code].presence,
      country_of_residence: row[:country].presence,
      tshirt_size: normalize_tshirt_size(row[:tshirt_size])
    }.compact

    Participant.create!(attrs)
  end

  def create_participant_event(participant)
    ParticipantEvent.create!(
      participant: participant,
      event: @event,
      status: :invited
    )
  end

  # The template's Groups column: names separated by commas or semicolons,
  # matched to the event's groups by name or slug, creating any that are new.
  # A name the event can't hold as a group (say, one whose slug would be empty
  # or taken) is reported and skipped rather than failing the participant.
  def apply_groups(participant_event, row, row_number)
    return unless @event.groups_enabled?

    names = row[:groups].to_s.split(/[;,]/).map { |name| name.gsub(/[[:space:]]+/, " ").strip }.reject(&:blank?)

    names.each do |name|
      group = find_or_build_group(name)
      if group.new_record? && !group.save
        add_error(row_number, row[:email], "Group #{name.inspect} not added: #{group.errors.full_messages.to_sentence}")
        next
      end
      GroupMembership.find_or_create_by!(group: group, participant_event: participant_event)
    end
  end

  def find_or_build_group(name)
    existing = @event.groups.find_by("LOWER(name) = LOWER(?)", name) || @event.groups.find_by(slug: name.downcase)
    return existing if existing

    # Same position rule as Admin::GroupsController#create: new groups go last.
    group = Group.new(event: @event, name: name, position: (@event.groups.maximum(:position) || -1) + 1)
    group.validate # fills in the slug, which may match an existing group's
    (group.slug.present? && @event.groups.find_by(slug: group.slug)) || group
  end

  def create_accommodation(participant_event, row)
    return unless row[:gender].present?

    gender = normalize_gender(row[:gender])
    return unless gender

    Accommodation.create!(
      participant_event: participant_event,
      gender_identity: gender
    )
  end

  GENDER_MAPPING = {
    "female" => "female",
    "male" => "male",
    "non_binary" => "non_binary",
    "non-binary" => "non_binary",
    "nonbinary" => "non_binary",
    "trans_female" => "trans_female",
    "trans female" => "trans_female",
    "trans_male" => "trans_male",
    "trans male" => "trans_male",
    "other" => "other"
  }.freeze

  def normalize_gender(gender_str)
    return nil if gender_str.blank?

    normalized = gender_str.to_s.downcase.strip
    GENDER_MAPPING[normalized]
  end

  def create_dietary(participant_event, row)
    return unless row[:dietary_requirements].present?

    dietary_text = row[:dietary_requirements]
    # "No allergies" mentions allergies too; it belongs in the notes, not the
    # life-threatening field the scanner raises a red alert for.
    is_allergy = dietary_text.to_s.downcase.include?("allerg") &&
      ClearsNegativeResponses.meaningful_response?(dietary_text.to_s)

    Dietary.create!(
      participant_event: participant_event,
      life_threatening_allergies: is_allergy ? dietary_text : nil,
      notes: is_allergy ? nil : dietary_text
    )
  end

  def create_medical(participant_event, row)
    return unless row[:medical_requirements].present?

    medical_text = row[:medical_requirements]
    return if medical_text.to_s.downcase.in?(%w[n/a na none no nil nothing nope -])

    Medical.create!(
      participant_event: participant_event,
      medical_conditions: medical_text
    )
  end

  def create_guardian_and_emergency_contact(participant_event, row, row_number)
    if row[:parent_email].present?
      # A sheet where the parent column was filled in with the participant's own
      # address would otherwise mail the minor their own guardian invite. Import
      # the participant anyway and flag the row so an admin can chase the real
      # parent address.
      if parent_email_matches_participant?(row)
        add_error(row_number, row[:email], "Parent email is the same as the participant's email - guardian not created")
      else
        guardian = find_or_create_guardian(row, row_number)
        create_guardian_participant_event(participant_event, guardian)
        if guardian.phone.present? && guardian.phone == participant_event.participant.phone
          add_error(row_number, row[:email], "Parent phone is the same as the participant's phone - the parent can't sign in to their portal with it")
        end
      end
    end

    if row[:emergency_first_name].present? && row[:emergency_phone].present?
      create_emergency_contact(participant_event, row)
    end
  end

  def parent_email_matches_participant?(row)
    row[:parent_email].to_s.strip.downcase == row[:email].to_s.strip.downcase
  end

  def find_or_create_guardian(row, row_number)
    email = row[:parent_email]&.downcase&.strip
    # Someone on file at another event isn't this import's to rewrite: they get
    # a separate row here (Guardian.only_on_event).
    guardian = Guardian.only_on_event(@event).find_by("LOWER(email) = ?", email)

    attrs = {
      legal_first_name: row[:parent_first_name],
      legal_last_name: row[:parent_last_name],
      email: email,
      phone: normalize_phone(row[:parent_phone])
    }.compact

    if guardian
      # The number belongs to another of their children here, which the model refuses.
      if attrs[:phone] && attrs[:phone] != guardian.phone && guardian.participants.exists?(phone: attrs[:phone])
        attrs.delete(:phone)
        add_error(row_number, row[:email], "Parent phone is the same as another participant's phone - kept the parent's number on file")
      end
      guardian.update!(attrs.except(:email))
      Guardians::Update.tell_old_address(guardian.guardian_participant_events.first)
      guardian
    else
      Guardian.create!(attrs)
    end
  end

  def create_guardian_participant_event(participant_event, guardian)
    GuardianParticipantEvent.create!(
      guardian: guardian,
      participant_event: participant_event,
      is_primary_guardian: true,
      status: :pending
    )
  end

  def create_emergency_contact(participant_event, row)
    name = [ row[:emergency_first_name], row[:emergency_last_name] ].compact.join(" ")
    return if name.blank?

    phone = normalize_phone(row[:emergency_phone])
    if phone.nil? && row[:emergency_phone].present?
      raise ArgumentError, "Emergency contact phone #{row[:emergency_phone].inspect} is not a valid phone number. Include the country code, for example +1 415 555 0132."
    end

    EmergencyContact.create!(
      participant_event: participant_event,
      name: name,
      phone: phone,
      email: row[:emergency_email].presence,
      relationship: row[:emergency_relationship].presence,
      priority: 1
    )
  end

  def create_travel(participant_event, row)
    mode = determine_travel_mode(row[:travel_mode])

    if mode == "plane" || has_flight_data?(row)
      create_flight_travel(participant_event, row)
    elsif mode.present?
      create_simple_travel(participant_event, row, mode)
    end
  end

  def has_flight_data?(row)
    row[:flight_1_departure_airport].present? || row[:flight_1_number].present?
  end

  def create_flight_travel(participant_event, row)
    if row[:flight_1_departure_airport].present?
      inbound = Travel.create!(
        participant_event: participant_event,
        direction: :inbound,
        mode: :plane,
        origin_address: row[:origin_address].presence
      )
      create_inbound_flight_legs(inbound, row)
    end

    if row[:outbound_departure_airport].present? || row[:outbound_flight_number].present?
      outbound = Travel.create!(
        participant_event: participant_event,
        direction: :outbound,
        mode: :plane
      )
      create_outbound_flight_legs(outbound, row)
    end
  end

  def create_inbound_flight_legs(travel, row)
    num_flights = row[:num_inbound_flights].to_i
    num_flights = 1 if num_flights < 1

    (1..[ num_flights, 3 ].min).each do |i|
      departure_airport = row[:"flight_#{i}_departure_airport"]
      arrival_airport = row[:"flight_#{i}_arrival_airport"]
      airline = row[:"flight_#{i}_airline"]
      flight_number = row[:"flight_#{i}_number"]
      date_str = row[:"flight_#{i}_date"]

      next if departure_airport.blank? && flight_number.blank?

      flight_code = [ airline, flight_number ].compact.join("").presence

      leg = TravelLeg.new(
        travel: travel,
        position: i - 1,
        departure_airport: departure_airport&.upcase,
        arrival_airport: arrival_airport&.upcase,
        flight_code: flight_code,
        departure_time: parse_date(date_str)&.beginning_of_day
      )
      leg.save!(validate: false)
    end
  end

  def create_outbound_flight_legs(travel, row)
    if row[:outbound_departure_airport].present? || row[:outbound_flight_number].present?
      flight_code = [ row[:outbound_airline], row[:outbound_flight_number] ].compact.join("").presence
      departure_date = parse_date(row[:outbound_date])

      leg = TravelLeg.new(
        travel: travel,
        position: 0,
        departure_airport: row[:outbound_departure_airport]&.upcase,
        flight_code: flight_code,
        departure_time: departure_date&.beginning_of_day
      )
      leg.save!(validate: false)
    end

    if row[:last_leg_departure_airport].present?
      flight_code = [ row[:last_leg_airline], row[:last_leg_number] ].compact.join("").presence

      leg = TravelLeg.new(
        travel: travel,
        position: 1,
        departure_airport: row[:last_leg_departure_airport]&.upcase,
        arrival_airport: row[:last_leg_arrival_airport]&.upcase,
        flight_code: flight_code,
        departure_time: parse_date(row[:last_leg_date])&.beginning_of_day
      )
      leg.save!(validate: false)
    end
  end

  def create_simple_travel(participant_event, row, mode)
    Travel.create!(
      participant_event: participant_event,
      direction: :inbound,
      mode: mode,
      origin_address: row[:origin_address].presence
    )
  end

  TRAVEL_MODE_MAPPING = {
    "flight" => "plane",
    "plane" => "plane",
    "car" => "car",
    "train" => "train",
    "bus" => "bus",
    "other" => "other"
  }.freeze

  def determine_travel_mode(mode_str)
    return nil if mode_str.blank?

    normalized = mode_str.to_s.downcase.strip
    TRAVEL_MODE_MAPPING[normalized] || begin
      if normalized.include?("fly") || normalized.include?("flight") || normalized.include?("plane")
        "plane"
      elsif normalized.include?("car") || normalized.include?("driv")
        "car"
      elsif normalized.include?("train")
        "train"
      elsif normalized.include?("bus")
        "bus"
      else
        "other"
      end
    end
  end

  TSHIRT_SIZE_MAPPING = {
    "xs" => "XS",
    "s" => "S",
    "m" => "M",
    "l" => "L",
    "xl" => "XL",
    "xxl" => "XXL",
    "2xl" => "XXL",
    "xxxl" => "XXXL",
    "3xl" => "XXXL"
  }.freeze

  # Returns E.164, or nil when the cell isn't a real number. See the matching
  # note in CsvImportService: never fall back to the raw string.
  def normalize_phone(phone_str)
    return nil if phone_str.blank?

    normalized = PhoneNormalizer.normalize(phone_str)
    if normalized.nil?
      Rails.logger.warn("[ProcessImportBatchJob] Dropping unparseable phone number #{phone_str.inspect}")
    end
    normalized
  end

  def normalize_tshirt_size(size_str)
    return nil if size_str.blank?

    normalized = size_str.to_s.downcase.strip
    TSHIRT_SIZE_MAPPING[normalized] || size_str.upcase
  end

  def parse_date(date_str)
    return nil if date_str.blank?

    has_four_digit_year = date_str.match?(/\b\d{4}\b/)

    if has_four_digit_year
      formats = [ "%m/%d/%Y", "%Y-%m-%d", "%d/%m/%Y", "%d-%m-%Y" ]
    else
      formats = [ "%m/%d/%y", "%d/%m/%y" ]
    end

    formats.each do |format|
      begin
        return Date.strptime(date_str, format)
      rescue ArgumentError
        next
      end
    end

    Date.parse(date_str)
  rescue ArgumentError
    nil
  end
end
