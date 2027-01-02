# Someone asking for a visa invitation letter to an event, moved here from
# Envoy. The letter comes before a place at the event: staff review the
# application, the letter is issued, and the applicant takes it to their
# embassy. A place comes from the event's own invitations, so this belongs to
# the event, and finds the person's registration (#registration) once they
# have one, whichever came first.
#
# Applicants sign in with Hack Club Auth, so a new application always has a
# user. Applications imported from Envoy don't until their owner signs in and
# claims them; `imported_at` marks those, and relaxes the checks on details
# Envoy never required.
#
# Everything the letter prints is frozen once it's sent (FROZEN_ONCE_SENT):
# embassies check letters against /verify, which reads this row.
class VisaLetterApplication < ApplicationRecord
  include NormalizesPhoneNumbers

  class InvalidTransition < StandardError; end

  ANSWER_LIMIT = 200
  Question = Data.define(:key, :label, :required, :template_ids)

  # The applicant's details are encrypted; a version would store them in plaintext.
  has_paper_trail skip: %i[full_name email nationality place_of_birth phone address custom_answers]

  self.implicit_order_column = "created_at"

  # Deterministic so the privacy hub can find an applicant by email.
  encrypts :email, deterministic: true
  serialize :custom_answers, coder: JSON
  encrypts :custom_answers
  encrypts :full_name, :nationality, :place_of_birth, :phone, :address
  # Declared after `encrypts`, so the address is normalized before it's
  # encrypted, and lookups by email are normalized the same way.
  normalizes :email, with: ->(email) { email.strip.downcase }

  belongs_to :event
  belongs_to :user, optional: true
  belongs_to :requested_template, class_name: "VisaLetterTemplate", optional: true
  belongs_to :visa_letter_invitation, optional: true
  belongs_to :reviewed_by, class_name: "User", optional: true
  has_one_attached :letter_pdf
  has_one_attached :approved_signature

  enum :status, { pending: "pending", approved: "approved", rejected: "rejected", letter_sent: "letter_sent" }
  enum :rejection_type, { soft: "soft", hard: "hard" }, prefix: :rejection

  FROZEN_ONCE_SENT = %w[
    event_id full_name email date_of_birth nationality place_of_birth phone address custom_answers requested_template_id approved_template
    reference_number verification_code letter_event_name letter_venue letter_address
    letter_city letter_country letter_starts_on letter_ends_on letter_issued_on
  ].freeze

  validates :full_name, :email, :date_of_birth, :nationality, presence: true
  validates :email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validates :place_of_birth, :phone, :address, presence: true, unless: :imported?
  validates :phone, e164_phone: true, allow_blank: true, unless: :imported?
  validates :user, presence: true, on: :create, unless: :imported?
  validates :user_id, uniqueness: { scope: :event_id }, allow_nil: true
  validates :reference_number, :verification_code, presence: true, uniqueness: true
  validates :rejection_type, :rejection_reason, presence: true, if: :rejected?
  validate :date_of_birth_in_past
  validate :check_letter_request, if: -> { pending? && !imported? && (new_record? || status_changed? || requested_template_id_changed? || custom_answers_changed?) }
  # Envoy's letters were issued already, and embassies still check them.
  validate :applicant_not_banned, on: :create, unless: :imported?
  validate :letter_unchanged, on: :update

  normalizes_phone_number :phone

  before_validation :assign_reference_number, :assign_verification_code, on: :create
  before_validation(on: :create) { self.submitted_at ||= Time.current }

  def custom_answers
    super.to_h
  end

  def imported?
    imported_at.present?
  end

  def hard_rejected?
    rejected? && rejection_hard?
  end

  def soft_rejected?
    rejected? && rejection_soft?
  end

  # Ask once per field. Without a preference, only shared answers are required.
  def self.questions_for(templates)
    fields = templates.to_h { |template| [ template.id, template.field_labels ] }
    fields.values.reduce({}, :merge).map do |key, label|
      ids = fields.filter_map { |id, labels| id if labels.key?(key) }
      Question.new(key, label, ids.size == fields.size, ids)
    end
  end

  def requested_letter_name
    # A template may have been reassigned to another event since submission.
    requested_template.name if requested_template && [ nil, event_id ].include?(requested_template.event_id)
  end

  def approve!(by:, notes: nil, template_id: nil)
    with_lock do
      raise InvalidTransition, "only a pending application can be approved" unless pending?
      # A ban can arrive after someone applies.
      raise InvalidTransition, "the applicant is banned from events" if Ban.banned?(email)

      choices = VisaLetterTemplate.available_for(event).to_a
      raise InvalidTransition, "there's no active visa letter template for #{event.name}" if choices.empty?

      template_id ||= choices.first.id if choices.one?
      template = choices.find { |choice| choice.id == template_id }
      raise InvalidTransition, "choose an available letter type for this event" unless template

      missing = template.missing_fields(self)
      raise InvalidTransition, "missing answers for #{missing.to_sentence}. Ask the applicant to resubmit." if missing.any?

      update!(status: :approved, reviewed_by: by, reviewed_at: Time.current, admin_notes: notes.presence || admin_notes,
        approved_template: template.snapshot, approved_signature: template.signature_image.blob)
    end
  end

  def reject!(by:, reason:, type: :soft, notes: nil)
    raise InvalidTransition, "only a pending application can be rejected" unless pending?

    update!(status: :rejected, rejection_type: type, rejection_reason: reason,
      reviewed_by: by, reviewed_at: Time.current, admin_notes: notes.presence || admin_notes)
  end

  # Withdraws a letter already sent: a mistake in what it says, or someone who
  # shouldn't have one after all. Embassies checking it at /verify no longer
  # get it confirmed, and the applicant can't download it again. A soft one
  # reopens their form, with their details, to correct and send for review;
  # a hard one doesn't. Approving it again issues a new letter under the same
  # reference number, with a verification code of its own.
  def invalidate_letter!(by:, reason:, type: :soft, notes: nil)
    raise InvalidTransition, "only a sent letter can be invalidated" unless letter_sent?

    update!(status: :rejected, rejection_type: type, rejection_reason: reason,
      reviewed_by: by, reviewed_at: Time.current, admin_notes: notes.presence || admin_notes)
  end

  # Every application whose letter, current or withdrawn, carries this code.
  def self.with_verification_code(code)
    find_by(verification_code: code) || find_by("withdrawn_verification_codes @> ARRAY[?]::varchar[]", code)
  end

  # Whether a letter printed with this code was withdrawn, whatever has become
  # of the application since: corrected, waiting for review, or issued again.
  def withdrawn_code?(code)
    code.in?(withdrawn_verification_codes) || (letter_issued_on.present? && !letter_sent?)
  end

  # A rejection of a letter that had been sent (#invalidate_letter!), rather
  # than of an application that never had one.
  def letter_invalidated?
    rejected? && letter_sent_at.present?
  end

  # Lets someone whose hard rejection was a mistake apply again.
  def downgrade_rejection!
    raise InvalidTransition, "only a hard rejection can be downgraded" unless hard_rejected?

    update!(rejection_type: :soft)
  end

  # Generate from the wording approved by staff, even if the original
  # template has since been edited or removed. The caller sends the PDF.
  def issue_letter!(issued_on: Date.current)
    raise InvalidTransition, "only an approved application can be issued a letter" unless approved?

    template = template_for_issue
    raise InvalidTransition, "no unambiguous visa letter template for #{event.name}" unless template
    raise InvalidTransition, "missing answers for this letter" if template.missing_fields(self).any?

    retire_verification_code if letter_issued_on.present?
    snapshot_letter_details(issued_on)
    pdf = VisaLetterPdfService.new(self, template: template).generate
    self.letter_pdf = { io: StringIO.new(pdf), filename: "visa-letter-#{reference_number}.pdf", content_type: "application/pdf" }
    self.status = :letter_sent
    self.letter_sent_at = Time.current
    save!
  end

  # Applying again after a rejection: the same application goes back to
  # review with the corrected details. Only a soft rejection allows it, unless
  # staff have since invited them to apply (`overriding_hard_rejection`).
  # An Envoy import sent again through Attend's form is Attend's from then on,
  # so it gets Attend's checks rather than Envoy's.
  def resubmit!(attributes, overriding_hard_rejection: false)
    unless soft_rejected? || (hard_rejected? && overriding_hard_rejection)
      raise InvalidTransition, "only a rejected application can be submitted again"
    end

    review = { status: :pending, approved_template: nil, rejection_type: nil, rejection_reason: nil,
      reviewed_by_id: nil, reviewed_at: nil, submitted_at: Time.current, imported_at: nil, letter_sent_at: nil }
    begin
      update!(attributes.merge(review))
    rescue ActiveRecord::RecordInvalid
      # Until they fix what's wrong it's still rejected, with the reason
      # they're answering. Their new details stay, for the form to show again.
      restore_attributes(review.keys)
      raise
    end
  end

  # What a new application can start with: the details Hack Club Auth holds
  # for the account, then anything their Attend profile has that HCA doesn't.
  # The applicant checks all of it against their passport. Not citizenship:
  # Attend holds nothing that says it, and the country they live in isn't it.
  # The form passes in the locked fields and addresses it has worked out.
  def self.prefill_for(user, locked: locked_by_hack_club_auth(user), addresses: hack_club_auth_addresses(user))
    claims = (user.oidc_claims || {}).to_h.stringify_keys
    participant = user.participant
    name = [ claims["legal_first_name"].presence || claims["given_name"], claims["legal_last_name"].presence || claims["family_name"] ].compact_blank.join(" ")
    name = participant&.full_name if name.blank? || name.include?(Participant::NAME_PLACEHOLDER)

    {
      full_name: name.presence,
      date_of_birth: participant&.date_of_birth,
      phone: claims["phone_number"].presence || participant&.phone,
      address: addresses.values.first || participant_address(participant)
    }.compact.merge(locked)
  end

  # The birthday Hack Club Auth holds for the account. Where it has one, the
  # letter uses it as it is: the applicant can't type a different one, and
  # changes it in Hack Club Auth instead.
  def self.locked_by_hack_club_auth(user)
    claims = (user.oidc_claims || {}).to_h.stringify_keys
    { date_of_birth: parse_date(claims["birthdate"]) }.compact
  end

  # The mailing addresses on the account in Hack Club Auth, primary first
  # (User#hack_club_auth_addresses), as { key => address }. Where there are
  # any, the letter uses one of them: the applicant picks which, and adds a
  # different one in Hack Club Auth.
  #
  # The form sends the key back, so it's a string, and points at the same
  # address however the list changes in between: HCA's id, or for the address
  # an older sign-in kept, which has none, one made from what it says.
  def self.hack_club_auth_addresses(user)
    addresses = user.hack_club_auth_addresses.filter_map do |address|
      formatted = address_from_claims(address)
      [ address["id"].to_s.presence || Digest::SHA256.hexdigest(formatted).first(16), formatted ] if formatted
    end
    addresses.to_h
  end

  # Envoy's applications have no account until their owner signs in. A Hack
  # Club account with the same verified email claims them, except where it
  # already has an application for that event.
  def self.claim_imported_for(user)
    return if user.email.blank? || user.hack_club_account_id.blank?

    where(user_id: nil, email: user.email).where.not(imported_at: nil).find_each do |application|
      next if where(event_id: application.event_id, user_id: user.id).exists?

      application.update_columns(user_id: user.id, updated_at: Time.current)
    end
  end

  def self.parse_date(value)
    Date.iso8601(value.to_s) if value.present?
  rescue Date::Error
    nil
  end

  # HCA sends its own address shape, OIDC's standard one, or nothing.
  def self.address_from_claims(address)
    return if address.blank?

    address = address.to_h.stringify_keys
    lines = [
      address["line_1"] || address["street_address"],
      address["line_2"],
      [ address["city"] || address["locality"], address["state"] || address["region"], address["postal_code"] ].compact_blank.join(", "),
      CountryCodes.normalize(address["country"]) || address["country"]
    ]
    lines.compact_blank.join("\n").presence
  end

  def self.participant_address(participant)
    return if participant.nil?

    [ participant.address_line_1, participant.address_line_2,
      [ participant.city, participant.state, participant.postal_code ].compact_blank.join(", "),
      participant.country_of_residence ].compact_blank.join("\n").presence
  end
  private_class_method :parse_date, :address_from_claims, :participant_address

  # Their registration for the event, if they have one: the one on their Hack
  # Club account's participant, otherwise one under their email, unless that
  # participant is someone else's account (the privacy hub's rule). Someone
  # invited hasn't signed in yet, so their participant has no account.
  # ParticipantEvent#visa_letter_application is the same match the other way.
  def registration
    self.class.registration_for(event, user_id: user_id, email: email)
  end

  # The same match for someone who hasn't applied yet (VisaLettersController).
  def self.registration_for(event, user_id:, email:)
    registrations = event.participant_events.joins(:participant).order(:created_at)
    email = email.to_s.strip.downcase
    return registrations.find_by("LOWER(participants.email) = ?", email) if user_id.nil?

    registrations.find_by(participants: { user_id: user_id }) ||
      registrations.where(participants: { user_id: [ nil, user_id ] }).find_by("LOWER(participants.email) = ?", email)
  end

  def letter_date_range
    return if letter_starts_on.nil?

    starts = letter_starts_on
    ends = letter_ends_on || starts
    if starts == ends
      starts.strftime("%B %-d, %Y")
    elsif starts.year == ends.year && starts.month == ends.month
      "#{starts.strftime('%B %-d')}–#{ends.strftime('%-d, %Y')}"
    elsif starts.year == ends.year
      "#{starts.strftime('%B %-d')} – #{ends.strftime('%B %-d, %Y')}"
    else
      "#{starts.strftime('%B %-d, %Y')} – #{ends.strftime('%B %-d, %Y')}"
    end
  end

  private

  def template_for_issue
    # Older approvals queued before template selection have no snapshot.
    return VisaLetterTemplate.for_event(event) unless approved_template

    template = VisaLetterTemplate.new(approved_template.except("id"))
    template.signature_image = approved_signature.blob if approved_signature.attached?
    template
  end

  def check_letter_request
    return unless event

    templates = VisaLetterTemplate.available_for(event).to_a
    if requested_template_id
      selected = templates.find { |template| template.id == requested_template_id }
      unless event.visa_letter_type_selection? && selected
        errors.add(:base, "That letter type is no longer available. Please check your selection.")
        return
      end
      templates = [ selected ]
    end

    self.class.questions_for(templates).each do |question|
      value = custom_answers.dig(question.key, "value")
      if question.required && value.blank?
        errors.add(:base, "#{question.label} is required")
      elsif value.present? && (value.length > ANSWER_LIMIT || value.match?(/[[:cntrl:]]/))
        errors.add(:base, "#{question.label} must be a single line of up to #{ANSWER_LIMIT} characters")
      end
    end
  end

  def snapshot_letter_details(issued_on)
    self.letter_event_name = event.name
    self.letter_venue = event.venue_name
    self.letter_address = event.location_address
    self.letter_city = event.location_city
    self.letter_country = event.location_country
    self.letter_starts_on = event.local_start_date
    self.letter_ends_on = event.local_end_date
    self.letter_issued_on = issued_on
  end

  # Envoy's formats, so imported and new letters look alike.
  def assign_reference_number
    self.reference_number ||= loop do
      candidate = "HC-#{SecureRandom.alphanumeric(8).upcase}"
      break candidate unless self.class.exists?(reference_number: candidate)
    end
  end

  # A letter that replaces a withdrawn one gets a new code, so the paper that
  # was withdrawn never checks out as this one.
  def retire_verification_code
    self.withdrawn_verification_codes += [ verification_code ]
    self.verification_code = nil
    assign_verification_code
  end

  def assign_verification_code
    self.verification_code ||= loop do
      candidate = SecureRandom.hex(16).upcase
      break candidate unless self.class.exists?(verification_code: candidate)
    end
  end

  # Envoy's rule and wording. Imported letters keep whatever Envoy accepted.
  def date_of_birth_in_past
    return if date_of_birth.blank?

    if date_of_birth >= Date.current
      errors.add(:date_of_birth, "must be in the past")
    elsif !imported? && date_of_birth > 13.years.ago.to_date
      errors.add(:date_of_birth, "must be at least 13 years old")
    end
  end

  def applicant_not_banned
    errors.add(:email, "is banned from events") if email.present? && Ban.banned?(email)
  end

  def letter_unchanged
    return unless status_in_database == "letter_sent"

    changed_fields = FROZEN_ONCE_SENT & changed
    changed_fields.each { |field| errors.add(field, "can't change once the letter has been sent") }
  end
end
