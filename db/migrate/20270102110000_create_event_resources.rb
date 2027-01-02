class CreateEventResources < ActiveRecord::Migration[8.1]
  def change
    create_table :event_resources, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.references :event, type: :uuid, null: false, foreign_key: true
      t.string :title, null: false
      t.text :external_url
      t.datetime :shared_at
      t.timestamps
    end
  end
end
