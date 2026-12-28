module RegistrationForm
  # The participant's own details: name, birthday, contact, address, sizing.
  class Profile
    FIELDS = %i[
      legal_first_name legal_last_name preferred_name phone date_of_birth pronouns
      address_line_1 address_line_2 city state postal_code country_of_residence
      tshirt_size engagement_preference engagement_notes
    ].freeze

    TOO_OLD_MESSAGE = "You will be 19 or older during this event, so you can't continue registering.".freeze

    attr_reader :participant_event

    def initialize(participant_event)
      @participant_event = participant_event
    end

    def participant = participant_event.participant

    # A birthday that ages the participant out is locked: changing it to one
    # that doesn't would let anyone past the age limit by retyping a year, so
    # it goes through staff as a change request instead. So is the birthday on
    # a registration that has been submitted: the profile step can come back
    # for a missing name, and a new birthday there could make a minor an adult
    # and drop the guardian their registration was submitted with. The profile
    # is one record for every event, so a registration submitted or signed
    # somewhere else locks the birthday and legal name here as well.
    def locked_identity_fields
      @locked_identity_fields ||=
        if participant_event.code_of_conduct_accepted_at.present? || participant.identity_relied_on_outside?(participant_event)
          participant.identity_fields_on_file
        elsif participant_event.too_old_for_event?
          [ :date_of_birth ]
        else
          []
        end
    end

    # Assigns without saving. The lock is applied to the attribute rather
    # than the keys sent, because Rails also accepts a date as
    # date_of_birth(1i), (2i) and (3i).
    def assign(attributes)
      locked = locked_identity_fields
      participant.assign_attributes(attributes)
      participant.restore_attributes(locked)
      participant
    end

    # For the API, which sends the whole section at once. The web wizard
    # saves through its own action, around its photo upload.
    def save(attributes)
      attributes = attributes.to_h.symbolize_keys.slice(*FIELDS)
      birthday_locked = participant_event.too_old_for_event?

      if attributes.key?(:country_of_residence) && attributes[:country_of_residence].present?
        country = CountryCodes.normalize(attributes[:country_of_residence])
        unless country
          return Result.failure(
            "#{attributes[:country_of_residence].to_s.inspect} isn't a country Attend knows. Send an ISO 3166-1 alpha-2 code (e.g. US) or the country's English name.",
            field: "country_of_residence"
          )
        end
        attributes[:country_of_residence] = country
      end

      ignored = locked_identity_fields.select do |field|
        attributes.key?(field) && attributes[field].to_s != participant.public_send(field).to_s
      end

      assign(attributes)
      if participant.tshirt_size.blank?
        participant.restore_attributes
        return Result.failure("Please select a t-shirt size", field: "tshirt_size")
      end

      unless participant.save
        errors = participant.errors.map { |error| { field: error.attribute.to_s, message: error.full_message } }
        participant.restore_attributes
        return Result.from_errors(errors)
      end

      # Saved even so: it's what they told us. From here the birthday is
      # locked and they can only ask staff to correct it.
      if !birthday_locked && participant_event.too_old_for_event?
        return Result.failure(TOO_OLD_MESSAGE, code: :too_old, field: "date_of_birth", ignored_fields: ignored)
      end

      Result.success(ignored_fields: ignored)
    end
  end
end
