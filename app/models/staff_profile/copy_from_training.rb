# Copies the details people gave before training (TrainingProfile) into their
# StaffProfile. Run once by the migration, and again from
# `rails staff_profiles:resync` for anything a pod on the previous release
# saved while this one was deploying.
#
# A copied profile has no emergency contact or health answer, so it skips
# validation and stays incomplete until its owner next saves it. Never
# overwrites a staff profile its owner has completed.
class StaffProfile::CopyFromTraining
  def self.call
    new.call
  end

  def call
    copied = 0

    PaperTrail.request(enabled: false) do
      TrainingProfile.find_each do |training_profile|
        staff_profile = StaffProfile.find_or_initialize_by(user_id: training_profile.user_id)
        next if staff_profile.completed_at.present?
        next if staff_profile.persisted? && staff_profile.updated_at >= training_profile.updated_at

        staff_profile.assign_attributes(training_profile.attributes.slice(*StaffProfile::CONTACT_FIELDS.map(&:to_s)))
        staff_profile.save!(validate: false)
        copied += 1
      end
    end

    copied
  end
end
