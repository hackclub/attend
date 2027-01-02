require "rails_helper"

RSpec.describe "Admin visa letters", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveJob::TestHelper

  let(:event) { create(:event, name: "Fictional Hackathon", visa_letters: "open", visa_letter_rejection_reasons: [ "The name doesn't match your passport." ]) }
  let(:admin) { create(:user, email: "visa-admin@example.com").tap { |user| create(:event_role_assignment, user: user, event: event, role: "event_admin") } }
  let(:application) { create(:visa_letter_application, event: event, full_name: "Ada Example") }

  before do
    create(:visa_letter_template, :default)
    sign_in admin
  end

  { "with the admin console beta" => true }.each do |ui, console|
    context ui do
      it "lists applications awaiting review, and finds one by reference number" do
        application
        letter_sent = create(:visa_letter_application, event: event, full_name: "Grace Sample", status: :letter_sent)

        get admin_event_visa_letters_path(event)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Ada Example")
        expect(response.body).not_to include("Grace Sample")

        get admin_event_visa_letters_path(event, status: "all", q: letter_sent.reference_number.downcase)

        expect(response.body).to include("Grace Sample")
        expect(response.body).not_to include("Ada Example")
      end

      # The entry is written by a job, so the page view itself is a read.
      it "shows an application and records that it was opened" do
        expect {
          get admin_event_visa_letter_path(event, application)
        }.to have_enqueued_job(AuditViewJob).and(not_change(AuditLog, :count))

        expect { perform_enqueued_jobs(only: AuditViewJob) }
          .to change { AuditLog.where(action: "view", record_id: application.id, actor: admin, event: event).count }.by(1)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Exampleland")
        expect(response.body).to include("Approve Application")
        expect(response.body).to include("The name doesn&#39;t match your passport.")
      end

      it "approves, and queues the letter" do
        expect {
          post approve_admin_event_visa_letter_path(event, application)
        }.to have_enqueued_job(GenerateVisaLetterJob).with(application)

        expect(application.reload).to be_approved
        expect(application.reviewed_by).to eq(admin)
        expect(AuditLog.where(action: "approve_letter", record_id: application.id)).to exist
      end

      context "with a choice of letter types" do
        let!(:stipend) do
          create(:visa_letter_template, event: event, name: "With travel stipend", custom_fields: "embassy_city = Embassy city",
            body: "To {{embassy_city}}. We will provide a travel stipend to {{participant_full_name}} for {{event_name}}. Reference {{reference_number}}.")
        end
        let(:standard) { VisaLetterTemplate.default_template }

        it "requires a choice and rejects inactive, unassigned and other events' templates" do
          inactive = create(:visa_letter_template, event: event, active: false, name: "Archived wording")
          unassigned = create(:visa_letter_template, name: "Unassigned wording")
          other = create(:visa_letter_template, event: create(:event), name: "Other wording")
          get admin_event_visa_letter_path(event, application)
          page = Capybara.string(response.body)
          expect(page).to have_unchecked_field("Default visa letter")
          expect(response.body).to include("We will provide a travel stipend")
          expect(page).to have_field("With travel stipend", disabled: true)
          expect(page).not_to have_field("Archived wording")
          expect(page).not_to have_field("Other wording")
          expect(page).not_to have_field("Unassigned wording")

          [ nil, inactive.id, other.id, unassigned.id, stipend.id ].each do |id|
            expect {
              post approve_admin_event_visa_letter_path(event, application), params: { template_id: id }
            }.not_to have_enqueued_job(GenerateVisaLetterJob)
            expect(application.reload).to be_pending
          end
          expect(flash[:alert]).to include("Embassy city")
        end

        it "issues the selected wording and signature even if the template changes while queued" do
          stipend.signature_image.attach(io: file_fixture("headshot.png").open, filename: "signature.png", content_type: "image/png")
          event.update!(visa_letter_type_selection: true)
          application.update!(requested_template: standard, custom_answers: { "embassy_city" => { "label" => "Embassy city", "value" => "Nairobi" } })
          get admin_event_visa_letter_path(event, application)
          expect(response.body).to include("Embassy city", "Nairobi", "Requested by applicant.", "Requested letter type")
          page = Capybara.string(response.body)
          expect(page).to have_unchecked_field("With travel stipend")
          expect(page).to have_unchecked_field("Default visa letter")

          post approve_admin_event_visa_letter_path(event, application), params: { template_id: stipend.id }
          expect(application.reload.approved_template["id"]).to eq(stipend.id)
          expect(application.approved_signature.blob).to eq(stipend.signature_image.blob)
          stipend.update!(name: "Renamed", body: VisaLetterTemplate::STARTER_BODY, custom_fields: nil, active: false)
          perform_enqueued_jobs(only: GenerateVisaLetterJob)

          expect(application.reload).to be_letter_sent
          text = PDF::Reader.new(StringIO.new(application.letter_pdf.download)).pages.map(&:text).join(" ").squish
          expect(text).to include("To Nairobi. We will provide a travel stipend to Ada Example for Fictional Hackathon.")
          get admin_event_visa_letter_path(event, application)
          expect(response.body).to include("With travel stipend")
          expect(application.update(custom_answers: {})).to be(false)
        end

        it "issues the global default even when the event has a stipend letter with a missing answer" do
          post approve_admin_event_visa_letter_path(event, application), params: { template_id: standard.id }
          perform_enqueued_jobs(only: GenerateVisaLetterJob)

          expect(application.reload).to be_letter_sent
          expect(application.approved_template["id"]).to eq(standard.id)
          text = letter_text(application.letter_pdf.download)
          expect(text).to include("Ada Example has been invited to attend Fictional Hackathon")
          expect(text).not_to include("travel stipend")
        end
      end

      it "rejects with a saved reason and emails the applicant" do
        expect {
          post reject_admin_event_visa_letter_path(event, application),
            params: { rejection_reason_preset: "The name doesn't match your passport.", rejection_type: "hard" }
        }.to have_enqueued_mail(VisaLetterMailer, :rejected)

        expect(application.reload).to be_hard_rejected
        expect(application.rejection_reason).to eq("The name doesn't match your passport.")
      end

      it "won't reject without a reason" do
        post reject_admin_event_visa_letter_path(event, application), params: { rejection_reason: "" }

        expect(application.reload).to be_pending
        expect(flash[:alert]).to eq("Rejection reason is required.")
      end

      it "softens a hard rejection" do
        application.reject!(by: admin, reason: "Duplicate", type: :hard)

        post downgrade_rejection_admin_event_visa_letter_path(event, application)

        expect(application.reload).to be_soft_rejected
      end

      context "once the letter is sent" do
        before do
          application.approve!(by: admin)
          application.issue_letter!
        end

        it "downloads it and resends it" do
          get letter_admin_event_visa_letter_path(event, application)
          expect(response.media_type).to eq("application/pdf")
          expect(response.body).to start_with("%PDF")

          expect {
            post resend_admin_event_visa_letter_path(event, application)
          }.to have_enqueued_mail(VisaLetterMailer, :letter_ready)

          get admin_event_visa_letter_path(event, application)
          expect(response.body).to include(application.verification_code)
          expect(response.body).not_to include("Visa outcome")
        end

        it "invalidates it, emails the applicant, and reopens their form" do
          get admin_event_visa_letter_path(event, application)
          expect(response.body).to include("Invalidate Letter")

          expect {
            post invalidate_admin_event_visa_letter_path(event, application),
              params: { invalidation_reason: "Your name doesn't match your passport.", invalidation_type: "soft" }
          }.to have_enqueued_mail(VisaLetterMailer, :letter_invalidated)

          expect(application.reload).to be_soft_rejected
          expect(application).to be_letter_invalidated
          expect(AuditLog.where(action: "invalidate_letter", record_id: application.id)).to exist

          get admin_event_visa_letter_path(event, application)
          expect(response.body).to include("Letter Invalidated", "Download withdrawn letter")
          expect(response.body).not_to include("Resend Email")
        end

        it "won't invalidate without a reason" do
          post invalidate_admin_event_visa_letter_path(event, application), params: { invalidation_reason: "" }

          expect(application.reload).to be_letter_sent
          expect(flash[:alert]).to eq("A reason is required.")
        end
      end

      it "shows their registration once they're invited, and their letter on their participant page" do
        get admin_event_visa_letter_path(event, application)
        expect(response.body).to include("Not registered")

        participant = create(:participant, user: application.user, email: application.email)
        registration = create(:participant_event, event: event, participant: participant, status: :invited)

        get admin_event_visa_letter_path(event, application)
        expect(response.body).to include(admin_event_participant_path(event, registration))
        expect(response.body).to include("Invited")

        get admin_event_participant_path(event, registration)
        expect(response.body).to include(application.reference_number)
        expect(response.body).to include(admin_event_visa_letter_path(event, application))
      end

      it "saves the team's notes" do
        patch admin_event_visa_letter_path(event, application), params: { visa_letter_application: { admin_notes: "Called to confirm" } }

        expect(application.reload.admin_notes).to eq("Called to confirm")
      end

      it "saves the event's visa letter settings" do
        event.update!(starts_at: Time.utc(2027, 3, 5, 17), ends_at: Time.utc(2027, 3, 7, 22))
        get edit_admin_event_visa_letter_settings_path(event)
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("a week before the event starts (February 26, 2027)")

        patch admin_event_visa_letter_settings_path(event), params: { event: {
          visa_letters: "invite_only", visa_letter_deadline: "2027-01-31", visa_letter_type_selection: "1",
          visa_letter_rejection_reasons: "Missing passport name\n\nWrong event\nMissing passport name"
        } }

        event.reload
        expect(event.visa_letters_mode).to eq("invite_only")
        expect(event).to be_visa_letter_type_selection
        expect(event.visa_letter_deadline_date).to eq(Date.new(2027, 1, 31))
        expect(event.visa_letter_rejection_reasons_list).to eq([ "Missing passport name", "Wrong event" ])
      end

      it "shows the module in the sidebar" do
        get admin_event_visa_letters_path(event)

        expect(response.body).to include(admin_event_visa_letters_path(event))
      end
    end
  end

  it "shows staff who can't review letters the letter's status, without a link to it" do
    ops = create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: "ops") }
    registration = create(:participant_event, event: event, participant: create(:participant, user: application.user, email: application.email))
    sign_in ops

    get admin_event_participant_path(event, registration)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include(application.reference_number)
    expect(response.body).not_to include(admin_event_visa_letter_path(event, application))
  end

  it "keeps staff who aren't event admins out" do
    %w[ops limited safeguarding_lead read_only].each do |role|
      staff = create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: role) }
      sign_in staff

      get admin_event_visa_letter_path(event, application)
      expect(response).to redirect_to(root_path), "#{role} could open an application"

      post approve_admin_event_visa_letter_path(event, application)
      expect(application.reload).to be_pending
    end
  end

  it "only lets event admins choose who can apply, from the event form and setup wizard too" do
    event.update!(visa_letters: "off")
    ops = create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: "ops") }
    sign_in ops

    patch admin_event_path(event), params: { event: { visa_letters: "open", name: "Renamed by ops" } }
    patch admin_event_setup_modules_path(event), params: { event: { visa_letters: "open", groups_enabled: "1" } }
    event.reload
    expect(event.name).to eq("Renamed by ops")
    expect(event.groups_enabled).to eq("1")
    expect(event.visa_letters_mode).to eq("off")

    sign_in admin
    patch admin_event_setup_modules_path(event), params: { event: { visa_letters: "open" } }
    expect(event.reload.visa_letters_mode).to eq("open")
  end
end
