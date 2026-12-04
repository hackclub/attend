# Who to call if something happens to a member of staff or a volunteer at an
# event (see StaffProfile). Separate from EmergencyContact, which belongs to
# a participant's registration. Global admins only.
class StaffEmergencyContact < ApplicationRecord
  include NormalizesPhoneNumbers

  self.implicit_order_column = "created_at"

  FIELDS = %i[name relationship phone email].freeze

  has_paper_trail skip: FIELDS

  belongs_to :staff_profile, inverse_of: :emergency_contacts

  encrypts(*FIELDS)

  normalizes :name, :relationship, with: ->(value) { value.to_s.squish.presence }
  normalizes :email, with: EmailAddress::NORMALIZER
  normalizes_phone_number :phone

  validates :name, presence: true, length: { maximum: 200 }
  validates :relationship, length: { maximum: 200 }
  validates :phone, presence: true, e164_phone: true
  validates :email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true

  # Whether a row of form fields was left empty.
  def self.blank_attributes?(attributes)
    attributes.to_h.with_indifferent_access.slice(*FIELDS).values.all?(&:blank?)
  end

  def phone_display
    PhoneNormalizer.national(phone)
  end
end
