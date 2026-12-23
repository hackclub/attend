# Which approval an MCP token descends from: every refresh hands its family on
# (see config/initializers/toolchest_refresh_rotation.rb). Null on tokens from
# before this; they get one the next time they are refreshed.
class AddFamilyIdToToolchestOauthAccessTokens < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  def change
    add_column :toolchest_oauth_access_tokens, :family_id, :string, if_not_exists: true
    add_index :toolchest_oauth_access_tokens, :family_id, algorithm: :concurrently, if_not_exists: true
  end
end
