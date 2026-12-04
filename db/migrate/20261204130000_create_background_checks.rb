# Background checks global admins have run on the people who work events,
# logged by hand from the provider's own dashboard.
class CreateBackgroundChecks < ActiveRecord::Migration[8.1]
  def change
    create_table :background_checks, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :recorded_by, type: :uuid, foreign_key: { to_table: :users, on_delete: :nullify }
      t.string :provider, null: false, default: "checkr"
      t.string :package
      t.string :status, null: false
      t.date :completed_on
      t.date :expires_on
      t.string :external_reference
      t.text :note
      t.timestamps
    end
  end
end
