module RegistrationForm
  # What a person's Hack Club account already says about them, in the shape
  # of a participant's own fields, so a registration starts filled in.
  class HackClubProfile
    BACKFILLED_WHEN_BLANK = %i[
      preferred_name phone date_of_birth address_line_1 address_line_2 city state postal_code country_of_residence
    ].freeze

    def initialize(user)
      @user = user
    end

    def attributes
      claims = @user.oidc_claims || {}
      address = @user.hack_club_auth_addresses.first || {}

      # Prefer legal names from HCA, fall back to given/family name
      attrs = {
        email: @user.email,
        legal_first_name: claims["legal_first_name"].presence || claims["given_name"].presence,
        legal_last_name: claims["legal_last_name"].presence || claims["family_name"].presence
      }

      attrs[:preferred_name] = claims["preferred_name"] if claims["preferred_name"].present?
      attrs[:phone] = claims["phone_number"] if claims["phone_number"].present?
      attrs[:date_of_birth] = Date.parse(claims["birthdate"]) if claims["birthdate"].present?

      # Handle both HCA API format (line_1) and OIDC format (street_address),
      # which an older sign-in's address can still be in
      attrs[:address_line_1] = address["line_1"] || address["street_address"] if (address["line_1"] || address["street_address"]).present?
      attrs[:address_line_2] = address["line_2"] if address["line_2"].present?
      attrs[:city] = address["city"] || address["locality"] if (address["city"] || address["locality"]).present?
      attrs[:state] = address["state"] || address["region"] if (address["state"] || address["region"]).present?
      attrs[:postal_code] = address["postal_code"] if address["postal_code"].present?
      attrs[:country_of_residence] = address["country"] if address["country"].present?

      attrs
    rescue Date::Error
      attrs
    end

    # Fills in only what the participant's record is missing.
    def backfill(participant)
      known = attributes
      updates = {}

      updates[:legal_first_name] = known[:legal_first_name] if Participant.name_placeholder?(participant.legal_first_name)
      updates[:legal_last_name] = known[:legal_last_name] if Participant.name_placeholder?(participant.legal_last_name)
      BACKFILLED_WHEN_BLANK.each do |field|
        updates[field] = known[field] if participant.public_send(field).blank? && known[field].present?
      end

      participant.update(updates) if updates.present?
    end
  end
end
