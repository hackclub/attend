require "rails_helper"

RSpec.describe "Staff profile", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:course) { create(:training_course, :published, access: "open") }
  let(:details) { staff_profile_form_params }

  def form_value(name)
    field = Nokogiri::HTML(response.body).at_css("[name='staff_profile[#{name}]']")
    field.name == "select" ? field.at_css("option[selected]")&.[]("value") : field["value"]
  end

  context "signed in with Hack Club Auth" do
    let(:learner) do
      create(:user, name: "Example Preferred", hack_club_account_id: "hca-example-42", oidc_claims: {
        "legal_first_name" => "Example", "legal_last_name" => "Learner",
        "phone_number" => "+12025550178",
        "addresses" => [
          { "line_1" => "9 Other Road", "city" => "Elsewhere", "country" => "CA", "primary" => false },
          { "line_1" => "2 Example Avenue", "line_2" => "Unit 3", "city" => "Exampleville", "state" => "VT", "postal_code" => "05401", "country" => "US", "primary" => true }
        ]
      })
    end

    before { sign_in learner }

    it "asks before any course, filled in from the account, and goes back to where they were" do
      get training_course_path(course)
      expect(response).to redirect_to(edit_staff_profile_path)

      get training_path
      expect(response).to redirect_to(edit_staff_profile_path)

      follow_redirect!
      expect(response.body).to include("Before you start", "filled in what your Hack Club account has", learner.email)
      expect(form_value(:full_name)).to eq("Example Learner")
      expect(form_value(:phone_number)).to eq("+12025550178")
      expect(form_value(:address_line_1)).to eq("2 Example Avenue")
      expect(form_value(:city)).to eq("Exampleville")
      expect(form_value(:country)).to eq("United States")

      patch staff_profile_path, params: { staff_profile: details.merge(full_name: "Example Learner") }
      expect(response).to redirect_to(training_path)
      follow_redirect!
      expect(response).to have_http_status(:ok)
    end

    it "keeps the name Hack Club Auth gave" do
      patch staff_profile_path, params: { staff_profile: details }
      expect(learner.reload.name).to eq("Example Preferred")
    end
  end

  context "signed in with an emailed code" do
    let(:volunteer) { create(:user, name: nil, email: "code-volunteer@example.com") }

    before do
      create(:event_volunteer, user: volunteer)
      sign_in volunteer
    end

    it "starts empty, and names the account from what they give" do
      get edit_staff_profile_path
      expect(response.body).not_to include("filled in what your Hack Club account has")
      expect(form_value(:full_name)).to be_nil
      expect(response.body).to include("code-volunteer@example.com")

      patch staff_profile_path, params: { staff_profile: details.merge(phone_number: "(202) 555-0143") }

      profile = volunteer.reload.staff_profile
      expect(profile.phone_number).to eq("+12025550143")
      expect(profile.connection_label).to eq("Parent or guardian of a participant")
      expect(volunteer.name).to eq("Example Volunteer")
    end
  end

  context "as anyone" do
    let(:learner) { create(:user) }

    before { sign_in learner }

    it "needs every required field and a real phone number" do
      patch staff_profile_path, params: { staff_profile: details.merge(connection_detail: "", phone_number: "555", city: " ") }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Tell us more can&#39;t be blank", "City can&#39;t be blank", "Phone number isn&#39;t one we can call")
      expect(learner.reload.staff_profile).to be_nil
    end

    it "turns away a connection that isn't on the list" do
      patch staff_profile_path, params: { staff_profile: details.merge(connection_type: "made_up") }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(learner.reload.staff_profile).to be_nil
    end

    it "keeps the phone number, address and connection encrypted and out of the version history" do
      patch staff_profile_path, params: { staff_profile: details }

      raw = StaffProfile.connection.select_one("SELECT full_name, phone_number, address_line_1, connection_detail FROM staff_profiles")
      expect(raw.values.join).not_to include("Example Volunteer", "+12025550143", "1 Example Street", "Example Participant")
      changes = PaperTrail::Version.where(item_type: %w[StaffProfile StaffEmergencyContact]).pluck(:object_changes).join
      expect(changes).not_to include("Example Volunteer", "+12025550143", "1 Example Street", "Example Participant", "Example Contact", "+12025550163")
    end

    it "lets them change their details later" do
      create(:staff_profile, user: learner)

      get edit_staff_profile_path
      expect(response.body).to include("Your details", "Save details")

      patch staff_profile_path, params: { staff_profile: { connection_type: "teacher", connection_detail: "Teacher at Example High" } }
      expect(response).to redirect_to(edit_staff_profile_path)
      expect(learner.reload.staff_profile.connection_detail).to eq("Teacher at Example High")
    end

    it "asks for an emergency contact and a health answer" do
      patch staff_profile_path, params: { staff_profile: details.merge(
        health_response: "",
        emergency_contacts_attributes: { "0" => { priority: 1, name: "", relationship: "", phone: "", email: "" } }
      ) }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Add an emergency contact", "Health information needs an answer")
      expect(learner.reload.staff_profile).to be_nil
    end

    it "needs something said when there's something to say about their health" do
      patch staff_profile_path, params: { staff_profile: details.merge(health_response: "details") }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.body).to include("Tell us what we should know about your health")

      patch staff_profile_path, params: { staff_profile: details.merge(health_response: "details", allergies: "Example allergy") }
      profile = learner.reload.staff_profile
      expect(profile.health_details).to eq([ [ "Allergies", "Example allergy" ] ])
      raw = StaffProfile.connection.select_value("SELECT allergies FROM staff_profiles")
      expect(raw).not_to include("Example allergy")
    end

    it "forgets health details once there's nothing to tell" do
      create(:staff_profile, user: learner, health_response: "details", medications: "Example medication")

      patch staff_profile_path, params: { staff_profile: { health_response: "nothing_to_add" } }
      expect(learner.reload.staff_profile.medications).to be_nil
    end

    it "takes a second emergency contact, and drops one whose fields are emptied" do
      patch staff_profile_path, params: { staff_profile: details.deep_merge(
        emergency_contacts_attributes: { "1" => { name: "Second Contact", phone: "(202) 555-0164" } }
      ) }
      contacts = learner.reload.staff_profile.emergency_contacts
      expect(contacts.map(&:name)).to eq([ "Example Contact", "Second Contact" ])
      expect(contacts.last.phone).to eq("+12025550164")

      patch staff_profile_path, params: { staff_profile: { emergency_contacts_attributes: {
        "0" => { id: contacts.first.id, name: "Example Contact", phone: "+12025550163" },
        "1" => { id: contacts.last.id, priority: 2, name: "", relationship: "", phone: "", email: "" }
      } } }
      expect(learner.reload.staff_profile.emergency_contacts.map(&:name)).to eq([ "Example Contact" ])
    end

    it "won't let the only emergency contact be removed" do
      profile = create(:staff_profile, user: learner)
      contact = profile.emergency_contacts.first

      patch staff_profile_path, params: { staff_profile: { emergency_contacts_attributes: {
        "0" => { id: contact.id, priority: 1, name: "", relationship: "", phone: "", email: "" }
      } } }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(profile.reload.emergency_contacts.count).to eq(1)
    end

    it "asks someone whose details came over from training for the rest, then sends them on" do
      create(:staff_profile, :contact_only, user: learner)
      expect(learner.staff_profile).not_to be_complete

      get edit_staff_profile_path
      expect(response.body).to include("Before you start", "We now ask for an emergency contact")
      expect(form_value(:full_name)).to eq("Example Volunteer")

      patch staff_profile_path, params: { staff_profile: details }
      expect(response).to redirect_to(training_path)
      expect(learner.reload.staff_profile).to be_complete
      expect(learner.staff_profile.completed_at).to be_present
    end

    it "sends the old training details address here" do
      get "/training/details"
      expect(response).to redirect_to("/staff-profile")
    end

    it "uses the profile's phone number as the one to call" do
      learner.update!(phone_number: "+12025550111")
      create(:staff_profile, user: learner, phone_number: "+12025550143")
      expect(learner.reload.phone).to eq("+12025550143")
    end
  end

  it "sends signed-out visitors to sign in" do
    get edit_staff_profile_path
    expect(response).to redirect_to(training_sign_in_path)
  end

  describe "on the event staff page" do
    let(:event) { create(:event) }
    let(:volunteer) { create(:event_volunteer, event: event).user }

    before do
      create(:staff_profile, user: volunteer, connection_detail: "Parent of Example Kid")
    end

    [ true ].each do |console|
      it "shows event admins how each person is connected and their phone (#{console ? "console" : "original"})" do
        admin = create(:event_role_assignment, event: event, role: "event_admin").user
        sign_in admin
        get select_admin_event_path(slug: event.slug)

        get admin_event_staff_index_path(event_slug: event.slug)
        expect(response.body).to include("Parent of Example Kid", "tel:+12025550143")
      end

      it "keeps phone numbers from staff who don't manage staff (#{console ? "console" : "original"})" do
        staff = create(:event_role_assignment, event: event, role: "ops").user
        sign_in staff
        get select_admin_event_path(slug: event.slug)

        get admin_event_staff_index_path(event_slug: event.slug)
        expect(response.body).to include("Parent of Example Kid")
        expect(response.body).not_to include("tel:+12025550143")
      end
    end
  end

  [ true ].each do |console|
    it "shows global admins everything on the user page (#{console ? "console" : "original"})" do
      admin = create(:user, global_role: "global_admin")
      profile = create(:staff_profile)
      sign_in admin

      get admin_user_path(profile.user)
      expect(response.body).to include("Parent of Example Participant", "tel:+12025550143", "1 Example Street", "Exampleton, VT, 05401")
    end
  end
end
