# Existing rows stay false: they count as confirmed.
class AddPendingAcceptanceToEventPlaces < ActiveRecord::Migration[8.1]
  def change
    %i[event_role_assignments series_role_assignments event_volunteers].each do |table|
      add_column table, :pending_acceptance, :boolean, default: false, null: false
    end
  end
end
