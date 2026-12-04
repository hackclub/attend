namespace :staff_profiles do
  desc "Copy training details saved since the migration into staff profiles"
  task resync: :environment do
    puts "Copied #{StaffProfile::CopyFromTraining.call} training profile(s)."
  end
end
