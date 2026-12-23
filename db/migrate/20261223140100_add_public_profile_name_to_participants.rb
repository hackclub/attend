class AddPublicProfileNameToParticipants < ActiveRecord::Migration[8.1]
  def change
    add_column :participants, :public_profile_name, :string, if_not_exists: true
  end
end
