# A scan that is undone is deleted, so a client following an event's scans
# with `since` never heard that one it holds is gone. Each deleted scan leaves
# its id here, and the scans feed lists the ids removed since the client last
# asked (Api::V1::ScansController#index).
class CreateScanRemovals < ActiveRecord::Migration[8.1]
  def change
    create_table :scan_removals, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.references :event, type: :uuid, null: false, index: false, foreign_key: { on_delete: :cascade }
      # The scan that was removed. Not a foreign key: the scan is gone.
      t.uuid :scan_id, null: false
      t.datetime :created_at, null: false
    end
    add_index :scan_removals, [ :event_id, :created_at ]
  end
end
