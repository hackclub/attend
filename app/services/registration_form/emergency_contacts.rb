module RegistrationForm
  # An adult's emergency contacts. (A minor's come from their guardian.)
  class EmergencyContacts
    attr_reader :participant_event

    def initialize(participant_event)
      @participant_event = participant_event
    end

    # nested is { emergency_contacts_attributes: ... } as
    # accepts_nested_attributes_for takes it, or {} to change nothing.
    def save(nested)
      errors = []

      ActiveRecord::Base.transaction do
        safeguarding_info = participant_event.safeguarding_info || participant_event.build_safeguarding_info

        unless safeguarding_info.save
          errors << "Safeguarding info: #{safeguarding_info.errors.full_messages.join(', ')}"
          raise ActiveRecord::Rollback
        end

        unless participant_event.update(nested)
          errors << "Emergency contacts: #{participant_event.errors.full_messages.join(', ')}"
          raise ActiveRecord::Rollback
        end

        if participant_event.emergency_contacts.reload.empty?
          errors << "Please add at least one emergency contact"
          raise ActiveRecord::Rollback
        end
      end

      errors.empty? ? Result.success : Result.failure(errors, field: "contacts")
    end
  end
end
