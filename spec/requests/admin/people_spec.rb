require "rails_helper"

RSpec.describe "Admin people", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:admin) { create(:user, global_role: "global_admin") }
  let(:event) { create(:event) }
  let(:organizer) { create(:event_role_assignment, event: event, role: "event_admin").user }
  let!(:profile) do
    create(:staff_profile, user: organizer, full_name: "Example Organizer", health_response: "details", allergies: "Example allergy")
  end

  describe "for anyone but a global admin" do
    it "keeps event admins and series owners out of every page" do
      owner = create(:series_role_assignment, :owner).user

      [ organizer, owner ].each do |user|
        sign_in user
        [ admin_people_path, admin_person_path(organizer), declarations_admin_person_path(organizer),
          training_admin_person_path(organizer), roles_admin_person_path(organizer), admin_people_declarations_path ].each do |path|
          get path
          expect(response).to redirect_to(admin_root_path), "#{path} was open"
          expect(response.body).not_to include("Example allergy", "1 Example Street")
        end
        sign_out user
      end
    end

    it "leaves People out of the side navigation" do
      sign_in organizer
      get admin_root_path
      follow_redirect! while response.redirect?
      expect(response.body).not_to include(admin_people_path)
    end
  end

  describe "for a global admin" do
    before { sign_in admin }

    it "lists staff, series teams, volunteers and anyone with a profile" do
      volunteer = create(:event_volunteer, event: event).user
      series_member = create(:series_role_assignment).user
      learner = create(:staff_profile, :contact_only).user
      bystander = create(:user, email: "bystander@example.com")

      get admin_people_path
      expect(response).to have_http_status(:ok)
      expect(response.body).to include(organizer.email, volunteer.email, series_member.email, learner.email, "People", "Safety reviews")
      expect(response.body).not_to include(bystander.email)
      # Nothing from inside a profile on the list.
      expect(response.body).not_to include("Example allergy", "1 Example Street", "Example Contact")
    end

    it "filters by how far along the profile is, and by who" do
      volunteer = create(:event_volunteer, event: event).user
      learner = create(:staff_profile, :contact_only).user

      get admin_people_path(profile: "complete")
      expect(response.body).to include(organizer.email)
      expect(response.body).not_to include(volunteer.email, learner.email)

      get admin_people_path(profile: "incomplete")
      expect(response.body).to include(learner.email)
      expect(response.body).not_to include(organizer.email, volunteer.email)

      get admin_people_path(profile: "none")
      expect(response.body).to include(volunteer.email)
      expect(response.body).not_to include(organizer.email, learner.email)

      get admin_people_path(search: volunteer.email)
      expect(response.body).to include(volunteer.email)
      expect(response.body).not_to include(organizer.email)
    end

    it "shows the whole profile, and records that it was opened" do
      expect { get admin_person_path(organizer) }.to have_enqueued_job(AuditViewJob)
        .with(hash_including(record_type: "StaffProfile", record_id: profile.id, actor_user_id: admin.id, metadata: { "what" => "staff_profile" }))

      expect(response.body).to include("Example Organizer", "tel:+12025550143", "1 Example Street", "Exampleton, VT, 05401",
        "Example Contact", "tel:+12025550163", "Example allergy")
    end

    it "says so when a profile is missing or unfinished" do
      get admin_person_path(create(:event_volunteer, event: event).user)
      expect(response.body).to include("No staff profile yet")

      get admin_person_path(create(:staff_profile, :contact_only).user)
      expect(response.body).to include("This profile isn't complete", "Not answered yet")
    end

    it "has their declarations, training and roles on tabs" do
      course = create(:training_course, :published)
      disclosure = organizer.training_disclosures.create!(course: course, question: "Example declaration?", answer: "yes")
      create(:event_volunteer, user: organizer)

      get declarations_admin_person_path(organizer)
      expect(response.body).to include(admin_people_declaration_path(disclosure), "Awaiting review")

      get training_admin_person_path(organizer)
      expect(response).to have_http_status(:ok)

      get roles_admin_person_path(organizer)
      expect(response.body).to include(event.name, "Event Admin", "Volunteering")
    end

    it "sends the old safety review addresses to their new home" do
      get "/admin/training/disclosures"
      expect(response).to redirect_to("/admin/people/declarations")
    end

    it "links people from the event staff page, with a profile status" do
      get select_admin_event_path(slug: event.slug)
      get admin_event_staff_index_path(event_slug: event.slug)
      expect(response.body).to include(admin_person_path(organizer), "Staff profile", "Complete")
    end
  end

  describe "the event staff page for an event admin" do
    it "shows whether a profile is complete and nothing private from it" do
      create(:event_volunteer, event: event)
      sign_in organizer
      get select_admin_event_path(slug: event.slug)

      get admin_event_staff_index_path(event_slug: event.slug)
      expect(response.body).to include("Complete", "Not started")
      expect(response.body).not_to include(admin_person_path(organizer), "1 Example Street", "Exampleton", "Example Contact", "+12025550163", "Example allergy")
    end

    it "keeps the profile status from staff who don't manage staff" do
      ops = create(:event_role_assignment, event: event, role: "ops").user
      sign_in ops
      get select_admin_event_path(slug: event.slug)

      get admin_event_staff_index_path(event_slug: event.slug)
      expect(response.body).not_to include("Staff profile")
    end
  end
end
