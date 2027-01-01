class AddVisaLetterChoicesAndAnswers < ActiveRecord::Migration[8.1]
  def change
    add_column :visa_letter_templates, :custom_fields, :text
    add_column :visa_letter_applications, :custom_answers, :text
    add_column :visa_letter_applications, :approved_template, :jsonb
  end
end
