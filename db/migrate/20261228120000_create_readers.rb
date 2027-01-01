# Check-in readers: unattended devices (a screen, an NFC reader and a QR
# scanner) that record scans at one scan point of one event. A reader pairs
# itself the way a TV signs in (ReaderPairing), then holds its own narrow
# credential and takes its configuration from its row here.
class CreateReaders < ActiveRecord::Migration[8.1]
  def change
    create_table :readers, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.references :event, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      # Null once the scan point is deleted: the reader then waits for a new one.
      t.references :scan_context, type: :uuid, null: true, foreign_key: { on_delete: :nullify }
      t.string :name, null: false
      # Only the keys staff have set. A missing key leaves the device's default.
      t.jsonb :settings, null: false, default: {}

      # Who approved the pairing, kept as history.
      t.references :paired_by, type: :uuid, null: true, foreign_key: { to_table: :users, on_delete: :nullify }
      t.datetime :paired_at, null: false
      # The staff member the reader's scans are recorded under. Starts as
      # whoever paired it; taking the reader over or moving it changes it.
      t.references :operator, type: :uuid, null: true, foreign_key: { to_table: :users, on_delete: :nullify }

      # Null between approval and the reader collecting its token.
      t.string :token_digest
      t.datetime :revoked_at
      t.references :revoked_by, type: :uuid, null: true, foreign_key: { to_table: :users, on_delete: :nullify }

      # As the device reported them. Not trusted.
      t.string :hardware
      t.string :serial
      t.string :firmware_version
      t.datetime :last_seen_at
      t.integer :queued_scans
      t.string :nfc_state
      t.bigint :uptime_seconds

      t.timestamps
    end
    add_index :readers, :token_digest, unique: true
    add_index :readers, [ :event_id, :revoked_at ]

    create_table :reader_pairings, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      # The reader's secret, which it polls with.
      t.string :device_code_digest, null: false
      # What the reader shows and a person types. Stored without its hyphen.
      t.string :user_code, null: false
      t.string :hardware
      t.string :serial
      t.string :firmware_version
      t.datetime :expires_at, null: false
      t.datetime :last_polled_at
      t.datetime :approved_at
      t.datetime :denied_at
      # When the reader collected its token. It is handed out once.
      t.datetime :collected_at
      t.references :reader, type: :uuid, null: true, foreign_key: { on_delete: :cascade }

      t.timestamps
    end
    add_index :reader_pairings, :device_code_digest, unique: true
    add_index :reader_pairings, :user_code, unique: true
    add_index :reader_pairings, :expires_at

    # Which reader made a scan. Null for a scan a person made.
    add_reference :scans, :reader, type: :uuid, null: true, foreign_key: { on_delete: :nullify }
  end
end
