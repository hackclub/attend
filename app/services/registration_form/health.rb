module RegistrationForm
  # Medical, dietary and accessibility answers. Each is its own record with
  # its own "nothing to add" or "I'd rather discuss privately" answer.
  class Health
    SECTIONS = {
      medical: "Medical information",
      dietary: "Dietary information",
      accessibility: "Accessibility information"
    }.freeze

    attr_reader :participant_event, :medical, :dietary, :accessibility

    def initialize(participant_event)
      @participant_event = participant_event
      @medical = participant_event.medical || participant_event.build_medical
      @dietary = participant_event.dietary || participant_event.build_dietary
      @accessibility = participant_event.accessibility || participant_event.build_accessibility
    end

    def record(section) = public_send(section)

    # Each argument is that record's attributes. `clear_details: true` with a
    # "nothing_to_add" answer wipes whatever details were there.
    def save(medical:, dietary:, accessibility:)
      sent = { medical: medical, dietary: dietary, accessibility: accessibility }
      records = SECTIONS.keys.map { |section| [ section, record(section), record_attributes(record(section), sent[section]) ] }

      records.each { |_section, record, attributes| record.assign_attributes(attributes) }
      unless records.all? { |_section, record, _attributes| record.valid? }
        errors = records.flat_map do |section, record, _attributes|
          record.errors.map do |error|
            { field: "#{section}.#{error.attribute}", message: "#{SECTIONS.fetch(section)}: #{error.full_message}" }
          end
        end
        return Result.from_errors(errors)
      end

      ActiveRecord::Base.transaction { records.each { |_section, record, _attributes| record.save! } }
      Result.success
    end

    # As the wizard words several problems: one sentence.
    def self.sentence(result) = result.messages.to_sentence

    private

    def record_attributes(record, attributes)
      values = attributes.to_h.symbolize_keys
      values[:diet_type] = nil if values.key?(:diet_type) && values[:diet_type].blank?
      clear = ActiveModel::Type::Boolean.new.cast(values.delete(:clear_details))
      # A series that hides the privacy notes offers no private follow-up, so a
      # new "private" answer is ignored; one already saved is kept.
      if values[:section_response] == "private" && participant_event.event.hide_privacy_notes? && !record.section_response_private?
        values.delete(:section_response)
      end
      if values[:section_response] == "nothing_to_add" && clear
        record.class.health_section_detail_fields.each do |field|
          values[field] = record.class.health_section_boolean_fields.include?(field) ? false : nil
        end
      end
      values
    end
  end
end
