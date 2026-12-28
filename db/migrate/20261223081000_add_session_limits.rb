# What ending someone's sessions needs. session_version is part of every web
# session (User#authenticatable_salt), so changing it signs them all out; null
# matches the sessions people already have. signed_in_at is when a phone last
# went through Hack Club Auth, carried along as its token is refreshed; null
# on older tokens, which count from when they were made.
class AddSessionLimits < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :session_version, :string, if_not_exists: true
    add_column :mobile_tokens, :signed_in_at, :datetime, if_not_exists: true
  end
end
