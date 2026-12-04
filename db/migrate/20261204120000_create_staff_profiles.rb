# One profile per account for everyone who works an event: staff, series
# teams and volunteers. Takes over from training_profiles, which stays in
# place for one release so pods still on the previous one keep working.
class CreateStaffProfiles < ActiveRecord::Migration[8.1]
  def change
    create_table :staff_profiles, id: :uuid do |t|
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }, index: { unique: true }
      t.text :full_name, null: false
      t.string :connection_type, null: false
      t.text :connection_detail, null: false
      t.text :phone_number, null: false
      t.text :address_line_1, null: false
      t.text :address_line_2
      t.text :city, null: false
      t.text :state
      t.text :postal_code
      t.text :country, null: false
      t.string :health_response
      t.text :allergies
      t.text :medical_conditions
      t.text :medications
      t.text :dietary_requirements
      t.text :health_notes
      t.datetime :completed_at
      t.timestamps
    end

    create_table :staff_emergency_contacts, id: :uuid do |t|
      t.references :staff_profile, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.text :name, null: false
      t.text :relationship
      t.text :phone, null: false
      t.text :email
      t.integer :priority, null: false, default: 1
      t.timestamps
    end
  end
end
