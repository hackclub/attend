class AddWithdrawnVerificationCodesToVisaLetterApplications < ActiveRecord::Migration[8.1]
  # The codes on letters that were withdrawn and replaced, so checking one
  # keeps answering that the letter isn't valid.
  disable_ddl_transaction!

  def change
    add_column :visa_letter_applications, :withdrawn_verification_codes, :string, array: true, default: [], null: false, if_not_exists: true
    add_index :visa_letter_applications, :withdrawn_verification_codes, using: :gin, algorithm: :concurrently, if_not_exists: true
  end
end
