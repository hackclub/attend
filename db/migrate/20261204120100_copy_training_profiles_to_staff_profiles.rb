# Carries the details people already gave before training into their staff
# profile. Rows saved by a pod still on the previous release while this
# deploys are picked up by `rails staff_profiles:resync`.
class CopyTrainingProfilesToStaffProfiles < ActiveRecord::Migration[8.1]
  def up
    StaffProfile::CopyFromTraining.call

    execute "UPDATE phone_numbers SET source = 'staff_profile' WHERE source = 'training_profile'"
  end

  def down
    execute "UPDATE phone_numbers SET source = 'training_profile' WHERE source = 'staff_profile'"
  end
end
