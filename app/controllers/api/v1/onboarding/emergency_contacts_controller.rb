module Api
  module V1
    module Onboarding
      # An adult's emergency contacts. A minor's come from their guardian.
      class EmergencyContactsController < BaseController
        FIELDS = %i[id name phone email relationship priority].freeze
        MAX_CONTACTS = 5

        before_action -> { require_section!(RegistrationForm::Steps::EMERGENCY) }
        before_action -> { require_editable!(RegistrationForm::Steps::EMERGENCY) }, only: :update

        def show
          render json: { emergency_contacts: serializer.emergency_contacts }
        end

        # The whole list: a contact that is left out is removed.
        def update
          sent = params.require(:emergency_contacts)
          unless sent.is_a?(Array) && sent.size.between?(1, MAX_CONTACTS)
            return render_problem("Send between 1 and #{MAX_CONTACTS} emergency contacts.", code: "invalid",
              errors: [ { field: "contacts", message: "Please add at least one emergency contact" } ])
          end

          existing_ids = registration.emergency_contacts.pluck(:id).map(&:to_s)
          contacts = sent.each_with_index.map do |contact, index|
            permitted = contact.permit(*FIELDS).to_h
            permitted["priority"] ||= index + 1
            permitted
          end
          if (unknown = contacts.filter_map { |c| c["id"].presence }.find { |id| !existing_ids.include?(id.to_s) })
            return render_problem("There's no emergency contact with id #{unknown} on this registration.", code: "invalid",
              errors: [ { field: "contacts", message: "Unknown contact id #{unknown}" } ])
          end

          kept = contacts.filter_map { |c| c["id"]&.to_s }
          removed = (existing_ids - kept).map { |id| { "id" => id, "_destroy" => "1" } }
          nested = (contacts + removed).each_with_index.to_h { |contact, i| [ i.to_s, contact ] }

          result = RegistrationForm::EmergencyContacts.new(registration).save(emergency_contacts_attributes: nested)
          return render_result_errors(result) unless result.ok?

          render_saved(:emergency_contacts, ->(fresh) { fresh.emergency_contacts })
        end
      end
    end
  end
end
