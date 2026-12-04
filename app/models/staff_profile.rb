# What Hack Club holds about someone who works its events, whether they're
# staff on an event, part of a series team, or a volunteer: who they are, how
# they're connected to the event, how to reach them, who to call if something
# happens to them, and anything a first responder would need to know.
#
# One per account, not per event, and kept up to date from /staff-profile.
# Someone signed in with Hack Club Auth starts from what their account holds
# (.prefill_for); someone signed in with an emailed code types it all in.
#
# Everything personal is encrypted and kept out of PaperTrail. The address,
# emergency contacts and health information are for global admins only; the
# organizers of an event see how someone is connected to it and their phone
# number, and whether the profile is complete.
class StaffProfile < ApplicationRecord
  self.implicit_order_column = "created_at"

  CONNECTION_TYPES = {
    "parent_guardian" => "Parent or guardian of a participant",
    "teacher" => "Teacher or school staff",
    "organizer" => "Event organizer",
    "hack_club_staff" => "Hack Club staff",
    "volunteer" => "Volunteer",
    "other" => "Something else"
  }.freeze

  ADDRESS_FIELDS = %i[address_line_1 address_line_2 city state postal_code country].freeze
  CONTACT_FIELDS = [ :full_name, :connection_type, :connection_detail, :phone_number, *ADDRESS_FIELDS ].freeze
  HEALTH_FIELDS = %i[allergies medical_conditions medications dietary_requirements health_notes].freeze
  ENCRYPTED_FIELDS = [ :full_name, :connection_detail, :phone_number, *ADDRESS_FIELDS, *HEALTH_FIELDS ].freeze

  MAX_EMERGENCY_CONTACTS = 2

  has_paper_trail skip: ENCRYPTED_FIELDS

  belongs_to :user
  has_many :emergency_contacts, -> { order(:priority, :created_at) },
    class_name: "StaffEmergencyContact", dependent: :destroy, inverse_of: :staff_profile

  # A blank row on the form is nobody; a saved contact whose row was emptied
  # is one the person wants gone.
  accepts_nested_attributes_for :emergency_contacts, allow_destroy: true,
    reject_if: ->(attributes) { attributes["id"].blank? && StaffEmergencyContact.blank_attributes?(attributes) }

  encrypts(*ENCRYPTED_FIELDS)

  enum :connection_type, CONNECTION_TYPES.keys.index_by(&:itself), prefix: :connection, validate: true
  enum :health_response, { nothing_to_add: "nothing_to_add", details: "details" }, prefix: :health, validate: { allow_nil: true }

  # After `encrypts`, so the normalized value is what gets encrypted.
  normalizes :full_name, :connection_detail, :address_line_1, :address_line_2, :city, :state, :postal_code, :country,
    *HEALTH_FIELDS, with: ->(value) { value.to_s.squish.presence }

  validates :full_name, :connection_type, :connection_detail, :phone_number, :address_line_1, :city, :country, presence: true
  validates :full_name, length: { maximum: 200 }
  validates :connection_detail, length: { maximum: 500 }
  validates(*HEALTH_FIELDS, length: { maximum: 2000 })
  validates :health_response, presence: { message: "needs an answer, even if there's nothing to tell us" }
  validate :phone_number_is_dialable
  validate :health_details_given
  validate :emergency_contact_count

  before_validation :normalize_phone_number
  before_validation :clear_health_details, if: :health_nothing_to_add?
  before_save :mark_completed
  after_save :name_user

  # What to fill the form with for someone who hasn't saved details yet:
  # their legal name, phone and primary address from Hack Club Auth, then
  # anything Attend already holds. Nothing for a code sign-in with no history.
  def self.prefill_for(user)
    claims = (user.oidc_claims || {}).to_h.stringify_keys
    address = user.hack_club_auth_addresses.first || {}
    hca_name = [
      claims["legal_first_name"].presence || claims["given_name"],
      claims["legal_last_name"].presence || claims["family_name"]
    ].compact_blank.join(" ")

    {
      full_name: hca_name.presence || user.name.presence,
      phone_number: claims["phone_number"].presence || user.phone_number.presence,
      address_line_1: address["line_1"] || address["street_address"],
      address_line_2: address["line_2"],
      city: address["city"] || address["locality"],
      state: address["state"] || address["region"],
      postal_code: address["postal_code"],
      # HCA sends an ISO code; the form's select lists names.
      country: CountryCodes.normalize(address["country"])
    }.compact_blank
  end

  # Everything the form asks for is there. Only a profile carried over from
  # the old training details can be saved and incomplete: those have contact
  # details but no emergency contact or health answer yet.
  def complete?
    persisted? && answered?
  end

  def emergency_contacts_attributes=(attributes)
    rows = attributes.respond_to?(:values) ? attributes.values : Array(attributes)
    super(rows.map do |row|
      row = row.to_h.with_indifferent_access
      row[:_destroy] = "1" if row[:id].present? && StaffEmergencyContact.blank_attributes?(row)
      row
    end)
  end

  def connection_label
    CONNECTION_TYPES[connection_type]
  end

  def phone_display
    PhoneNormalizer.national(phone_number)
  end

  def address_lines
    [
      address_line_1,
      address_line_2,
      [ city, state, postal_code ].compact_blank.join(", "),
      country
    ].compact_blank
  end

  # The health answers someone gave, labelled, for the people allowed to
  # read them.
  def health_details
    HEALTH_FIELDS.filter_map do |field|
      value = public_send(field)
      [ self.class.human_attribute_name(field), value ] if value.present?
    end
  end

  private

  def normalize_phone_number
    return if phone_number.blank?

    self.phone_number = PhoneNormalizer.normalize(phone_number) || phone_number.to_s.strip
  end

  def phone_number_is_dialable
    return if phone_number.blank? || PhoneNormalizer.valid?(phone_number)

    errors.add(:phone_number, "isn't one we can call. Include the country code if it's outside the US.")
  end

  def clear_health_details
    HEALTH_FIELDS.each { |field| public_send(:"#{field}=", nil) }
  end

  def health_details_given
    return unless health_details?
    return if HEALTH_FIELDS.any? { |field| public_send(field).present? }

    errors.add(:base, "Tell us what we should know about your health, or choose \"Nothing to tell you\".")
  end

  def emergency_contact_count
    kept = emergency_contacts.reject(&:marked_for_destruction?)

    if kept.empty?
      errors.add(:base, "Add an emergency contact: someone we can call if something happens to you.")
    elsif kept.size > MAX_EMERGENCY_CONTACTS
      errors.add(:base, "You can give up to #{MAX_EMERGENCY_CONTACTS} emergency contacts.")
    end
  end

  def answered?
    health_response.present? && emergency_contacts.reject(&:marked_for_destruction?).any?
  end

  # Skipped for a profile copied over without validation, which has neither.
  def mark_completed
    self.completed_at ||= Time.current if answered?
  end

  # Code sign-ins arrive with no name at all, which leaves staff pages showing
  # an email address. Never overwrites a name from Hack Club Auth.
  def name_user
    user.update_column(:name, full_name) if user.name.blank?
  end
end
