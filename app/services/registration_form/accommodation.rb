module RegistrationForm
  # What rooming needs to know: gender identity and who they'd share with.
  class Accommodation
    attr_reader :participant_event, :record

    def initialize(participant_event)
      @participant_event = participant_event
      @record = participant_event.accommodation || participant_event.build_accommodation
    end

    def save(attributes)
      attributes = ActiveSupport::HashWithIndifferentAccess.new(attributes.to_h)
      @record.assign_attributes(attributes)

      gender_base = attributes[:gender_base]
      is_transgender = ActiveRecord::Type::Boolean.new.cast(attributes[:is_transgender])

      return Result.failure("Please select your gender identity", field: "gender_base") if gender_base.blank?

      # Require preferred roommate genders for non-binary/trans identities
      if gender_base == "non_binary" || is_transgender
        preferred = attributes[:preferred_roommate_genders]
        if preferred.blank? || Array(preferred).reject(&:blank?).empty?
          return Result.failure("Please select which gender(s) you'd like to be paired with", field: "preferred_roommate_genders")
        end
      end

      return Result.success if @record.save

      Result.from_errors(@record.errors.map { |e| { field: e.attribute.to_s, message: e.full_message } }, code: :record_invalid)
    end
  end
end
