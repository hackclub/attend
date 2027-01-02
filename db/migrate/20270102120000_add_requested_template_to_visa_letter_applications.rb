class AddRequestedTemplateToVisaLetterApplications < ActiveRecord::Migration[8.1]
  def change
    add_reference :visa_letter_applications, :requested_template, type: :uuid,
      foreign_key: { to_table: :visa_letter_templates, on_delete: :nullify }
  end
end
