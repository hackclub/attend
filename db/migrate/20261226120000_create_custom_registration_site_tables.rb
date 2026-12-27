# What an event needs to run registration on its own site with Attend behind
# it: short-lived credentials for one registration, somewhere to send status
# changes, and the list of sites the event runs.
class CreateCustomRegistrationSiteTables < ActiveRecord::Migration[8.1]
  def change
    # The origins (scheme + host) of the event's own registration site.
    # Browsers on these may call the Registration API, and the hosted signing
    # page only returns people to one of them.
    add_column :events, :registration_site_origins, :string, array: true, default: [], null: false

    create_table :registration_tokens, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.references :participant_event, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      # "api" for the Registration API, "signing" for one visit to the hosted
      # signing page.
      t.string :purpose, null: false, default: "api"
      t.string :token_digest, null: false
      # Signing only: where the hosted page sends the participant afterwards.
      t.string :return_url
      # The key that minted it, for the audit log. Ids only: a revoked key's
      # row stays, so these never dangle.
      t.uuid :event_api_token_id
      t.uuid :series_api_token_id
      t.datetime :expires_at, null: false
      t.datetime :last_used_at
      t.datetime :revoked_at

      t.timestamps
    end
    add_index :registration_tokens, :token_digest, unique: true
    add_index :registration_tokens, :expires_at

    create_table :webhook_endpoints, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.references :event, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.references :user, type: :uuid, null: true, foreign_key: { on_delete: :nullify }
      t.string :url, null: false
      t.string :description
      # Encrypted (Active Record Encryption). Deliveries are signed with it.
      t.text :secret, null: false
      t.datetime :disabled_at
      t.string :disabled_reason
      t.integer :consecutive_failures, null: false, default: 0
      t.datetime :last_success_at

      t.timestamps
    end

    create_table :webhook_deliveries, id: :uuid, default: -> { "gen_random_uuid()" } do |t|
      t.references :webhook_endpoint, type: :uuid, null: false, foreign_key: { on_delete: :cascade }
      t.string :event_type, null: false
      t.jsonb :payload, null: false, default: {}
      t.string :status, null: false, default: "pending"
      t.integer :attempts, null: false, default: 0
      t.integer :response_code
      t.string :last_error
      t.datetime :delivered_at

      t.timestamps
    end
    add_index :webhook_deliveries, [ :webhook_endpoint_id, :created_at ]
    add_index :webhook_deliveries, :created_at
  end
end
