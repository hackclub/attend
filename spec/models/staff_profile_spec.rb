require "rails_helper"

RSpec.describe StaffProfile do
  it "is complete once it has an emergency contact and a health answer" do
    profile = create(:staff_profile)
    expect(profile).to be_complete
    expect(profile.completed_at).to be_present
  end

  it "takes at most two emergency contacts" do
    profile = build(:staff_profile)
    2.times { |i| profile.emergency_contacts.build(name: "Example Extra #{i}", phone: "+1202555017#{i}", priority: i + 2) }
    expect(profile).not_to be_valid
    expect(profile.errors.full_messages.to_sentence).to include("up to 2 emergency contacts")
  end

  it "needs an emergency contact number that can be called" do
    profile = build(:staff_profile)
    profile.emergency_contacts.first.phone = "555"
    expect(profile).not_to be_valid
  end

  it "encrypts everything personal, on the profile and its contacts" do
    profile = create(:staff_profile, health_response: "details", address_line_2: "Unit 3",
      **described_class::HEALTH_FIELDS.index_with { |field| "Example #{field}" })
    raw = described_class.connection.select_one("SELECT * FROM staff_profiles").slice(*described_class::ENCRYPTED_FIELDS.map(&:to_s))
    expect(raw.values.compact.size).to eq(described_class::ENCRYPTED_FIELDS.size)
    # Every column holds an encryption envelope. Short values (a two-letter state) aren't
    # matched against the ciphertext: base64 produces them by chance.
    expect(raw.values).to all(start_with('{"p":'))
    expect(raw.values.join).not_to include("Example", "Unit 3", "+1202", "05401", "United States")

    contact = StaffEmergencyContact.connection.select_one("SELECT name, relationship, phone FROM staff_emergency_contacts")
    expect(contact.values.join).not_to include("Example Contact", "Partner", "+12025550163")
    expect(profile.emergency_contacts.first.name).to eq("Example Contact")
  end

  describe StaffProfile::CopyFromTraining do
    let(:user) { create(:user) }

    it "carries training details over as an incomplete staff profile" do
      create(:training_profile, user: user, city: "Exampleton")

      expect(described_class.call).to eq(1)

      profile = user.reload.staff_profile
      expect(profile).to have_attributes(full_name: "Example Volunteer", phone_number: "+12025550143", city: "Exampleton", connection_type: "parent_guardian")
      expect(profile).not_to be_complete
      expect(profile.completed_at).to be_nil
      expect(PaperTrail::Version.where(item_type: "StaffProfile")).to be_empty
    end

    it "picks up details saved since, and leaves a completed profile alone" do
      training = create(:training_profile, user: user)
      described_class.call
      training.update!(city: "Newer Town")
      training.update_column(:updated_at, 1.minute.from_now)

      expect(described_class.call).to eq(1)
      expect(user.reload.staff_profile.city).to eq("Newer Town")

      done = create(:staff_profile, city: "Finished City")
      create(:training_profile, user: done.user, city: "Old Town").update_column(:updated_at, 1.hour.from_now)
      described_class.call
      expect(done.reload.city).to eq("Finished City")
    end
  end
end
