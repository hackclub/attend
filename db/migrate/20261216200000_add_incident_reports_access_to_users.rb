# Reports to HQ (/admin/incidents) are no longer open to every global admin:
# each one needs this switched on, from their user page. Everyone who is a
# global admin today keeps the access they already have.
class AddIncidentReportsAccessToUsers < ActiveRecord::Migration[8.1]
  def change
    add_column :users, :incident_reports_access, :boolean, default: false, null: false

    up_only do
      execute "UPDATE users SET incident_reports_access = TRUE WHERE global_role = 'global_admin'"
    end
  end
end
