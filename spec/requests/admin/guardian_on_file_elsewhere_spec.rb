require "rails_helper"

# A Guardian row is shared by every registration it is linked to, and its
# contact details are what the portal center checks. Staff of one event must
# not be able to pick up or rewrite a row another event relies on.
RSpec.describe "Guardians on file at another event", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event) }
  let(:participant_event) { create(:participant_event, event: event) }
  let(:guardian) do
    create(:guardian, :with_address, legal_first_name: "Robin", legal_last_name: "Example",
      email: "robin.parent@example.com", phone: "+12025550123")
  end
  let!(:other_link) { create(:guardian_participant_event, guardian: guardian) }

  def staff(role)
    create(:user).tap { |user| EventRoleAssignment.create!(user: user, event: event, role: role) }
  end

  def link_guardian(phone: "+12025550188")
    post link_guardian_admin_event_participant_path(event.slug, participant_event), params: {
      guardian_first_name: "Other", guardian_last_name: "Name",
      guardian_email: "Robin.Parent@example.com", guardian_phone: phone, guardian_relationship: "Parent"
    }
  end

  def import(parent)
    batch = ImportBatch.create!(event: event, status: :pending, total_count: 1, send_invitations: false,
      rows_data: [ { email: "kid@example.com", legal_first_name: "Pat", legal_last_name: "Example", **parent } ])
    ProcessImportBatchJob.perform_now(batch.id)
    batch.reload
  end

  it "gives a registration its own guardian row when staff link someone another event has" do
    sign_in staff("event_admin")

    expect { link_guardian }.to change(Guardian, :count).by(1).and not_change { guardian.reload.attributes }

    linked = participant_event.guardians.sole
    expect(linked).not_to eq(guardian)
    expect(linked).to have_attributes(email: "robin.parent@example.com", phone: "+12025550188", address_line_1: nil)
  end

  it "still reuses a guardian who is only on this event" do
    sibling = create(:guardian_participant_event, participant_event: create(:participant_event, event: event),
      guardian: create(:guardian, email: "local.parent@example.com"))
    sign_in staff("event_admin")

    post link_guardian_admin_event_participant_path(event.slug, participant_event), params: {
      guardian_first_name: "Jane", guardian_last_name: "Guardian", guardian_email: "local.parent@example.com",
      guardian_phone: "+12025550188", guardian_relationship: "Parent"
    }

    expect(participant_event.guardians.sole).to eq(sibling.guardian)
  end

  it "leaves the row alone in an import, and imports with a row of its own" do
    parent = { parent_first_name: "Other", parent_last_name: "Name", parent_email: "robin.parent@example.com", parent_phone: "+12025550188" }

    expect { expect(import(parent).imported_count).to eq(1) }.not_to change { guardian.reload.attributes }

    expect(event.participant_events.sole.guardians.sole).to have_attributes(phone: "+12025550188", address_line_1: nil)
  end

  it "does the same in the CSV import service" do
    csv = <<~CSV
      Email,First Name,Last Name,Parent First Name,Parent Last Name,Parent Email,Parent Phone
      kid@example.com,Pat,Example,Other,Name,robin.parent@example.com,+12025550188
    CSV
    service = CsvImportService.new(event: event, send_invitations: false)

    expect { service.import(csv) }.not_to change { guardian.reload.attributes }
    expect(event.participant_events.sole.guardians.sole.phone).to eq("+12025550188")
  end

  describe "changing the phone of a guardian who is only on this event" do
    let(:local) { create(:guardian, email: "local.parent@example.com", phone: "+12025550123") }
    let!(:link) { create(:guardian_participant_event, participant_event: create(:participant_event, event: event), guardian: local) }
    let(:notice) { [ GuardianMailer, :contact_details_changed ] }

    def link_local(phone)
      registration = create(:participant_event, event: event)
      post link_guardian_admin_event_participant_path(event.slug, registration), params: {
        guardian_first_name: "Jane", guardian_last_name: "Guardian", guardian_email: local.email,
        guardian_phone: phone, guardian_relationship: "Parent"
      }
      expect(registration.guardians.sole).to eq(local)
    end

    def rows(phone, **extra)
      %w[one two].map do |name|
        { email: "#{name}@example.com", legal_first_name: name, legal_last_name: "Example", parent_first_name: "Jane",
          parent_last_name: "Guardian", parent_email: local.email, parent_phone: phone, **extra }
      end
    end

    def import_with_job(rows)
      batch = ImportBatch.create!(event: event, status: :pending, total_count: rows.size, send_invitations: false, rows_data: rows)
      ProcessImportBatchJob.perform_now(batch.id)
      batch.reload.imported_count
    end

    def import_with_service(rows)
      headers = CsvImportService::COLUMN_MAPPING.invert.values_at(*rows.first.keys)
      csv = [ headers, *rows.map(&:values) ].map(&:to_csv).join
      CsvImportService.new(event: event, send_invitations: false).import(csv).imported_count
    end

    it "tells them when staff link them again with a new number" do
      sign_in staff("event_admin")

      expect { link_local("+12025550123") }.not_to have_enqueued_mail(*notice)
      expect { link_local("+12025550188") }.to have_enqueued_mail(*notice).once
        .with(guardian_participant_event: link, email: local.email, changed: %w[phone], by_staff: true)
    end

    %i[import_with_job import_with_service].each do |import|
      it "tells them once for a whole sheet, and only if it was saved (#{import})" do
        expect { expect(send(import, rows("+12025550188", emergency_first_name: "Sam", emergency_phone: "12"))).to eq(0) }
          .not_to have_enqueued_mail(*notice)
        expect(local.reload.phone).to eq("+12025550123")

        expect { expect(send(import, rows("+12025550188"))).to eq(2) }.to have_enqueued_mail(*notice).once
          .with(guardian_participant_event: link, email: local.email, changed: %w[phone], by_staff: true)
      end
    end
  end

  describe "a guardian row both events link to" do
    let!(:link) { create(:guardian_participant_event, guardian: guardian, participant_event: participant_event) }
    let(:changes) { { guardian: { email: "changed@example.com", phone: "+12025550188" } } }

    it "is neither shown nor changed by one event's staff" do
      %w[event_admin ops safeguarding_lead].each do |role|
        sign_in staff(role)

        get edit_admin_event_participant_guardian_path(event.slug, participant_event, link)
        expect(response).to redirect_to(admin_event_participant_path(event, participant_event))
        expect(response.body).not_to include("1 Example Street")

        expect {
          patch admin_event_participant_guardian_path(event.slug, participant_event, link), params: changes
        }.not_to change { guardian.reload.attributes }
        expect(flash[:alert]).to include("only someone who is an admin there too")
      end
    end

    it "isn't linked a second time to the same registration" do
      sign_in staff("event_admin")

      expect { link_guardian }.not_to change { [ Guardian.count, participant_event.guardian_participant_events.count, guardian.reload.attributes ] }
      expect(flash[:alert]).to eq("Guardian already linked to this participant.")
    end

    it "opens for a series organizer who runs both events" do
      series = create(:event_series)
      [ event, other_link.participant_event.event ].each { |shared| shared.update!(event_series: series) }
      organizer = create(:user)
      SeriesRoleAssignment.create!(user: organizer, event_series: series, role: :organizer)
      sign_in organizer

      get edit_admin_event_participant_guardian_path(event.slug, participant_event, link)
      expect(response).to have_http_status(:ok)
      patch admin_event_participant_guardian_path(event.slug, participant_event, link), params: changes

      expect(guardian.reload.email).to eq("changed@example.com")
    end

    it "can still be corrected by a global admin" do
      sign_in create(:user, global_role: "global_admin")

      get edit_admin_event_participant_guardian_path(event.slug, participant_event, link)
      expect(response).to have_http_status(:ok)
      patch admin_event_participant_guardian_path(event.slug, participant_event, link), params: changes

      expect(guardian.reload.email).to eq("changed@example.com")
    end
  end
end
