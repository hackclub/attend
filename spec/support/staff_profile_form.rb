# What the staff profile form posts when everything is filled in.
module StaffProfileForm
  def staff_profile_form_params(**overrides)
    FactoryBot.attributes_for(:staff_profile).except(:emergency_contacts).merge(
      emergency_contacts_attributes: {
        "0" => { priority: 1, name: "Example Contact", relationship: "Partner", phone: "+12025550163", email: "" },
        "1" => { priority: 2, name: "", relationship: "", phone: "", email: "" }
      }
    ).merge(overrides)
  end
end

RSpec.configure { |config| config.include StaffProfileForm, type: :request }
