class AddPublicProfileShowPronounsToParticipants < ActiveRecord::Migration[8.1]
  def change
    add_column :participants, :public_profile_show_pronouns, :boolean, default: false, null: false, if_not_exists: true
  end
end
