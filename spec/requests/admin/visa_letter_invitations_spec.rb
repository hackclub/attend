require "rails_helper"

RSpec.describe "Admin visa letter invitations", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, visa_letters: "invite_only") }
  let(:admin) { create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: "event_admin") } }

  before { sign_in admin }

  { "with the admin console beta" => true }.each do |ui, console|
    context ui do
      it "invites people, skipping addresses it can't use" do
        create(:ban, email: "banned-invitee@example.com")

        expect {
          post admin_event_visa_letter_invitations_path(event),
            params: { emails: "first@example.com, Second@Example.com\nnot-an-email\nbanned-invitee@example.com" }
        }.to have_enqueued_mail(VisaLetterMailer, :invitation_to_apply).exactly(2).times

        expect(event.visa_letter_invitations.pluck(:email)).to contain_exactly("first@example.com", "second@example.com")
        expect(flash[:alert]).to include("not-an-email", "banned-invitee@example.com")
        expect(AuditLog.where(record_type: "VisaLetterInvitation", action: "create").pluck(:record_id))
          .to match_array(event.visa_letter_invitations.ids)

        get admin_event_visa_letter_invitations_path(event)
        expect(response.body).to include("first@example.com", "Pending")
      end

      it "doesn't invite someone whose application is in review or has its letter" do
        create(:visa_letter_application, event: event, email: "in-review@example.com")
        create(:visa_letter_application, event: event, email: "has-letter@example.com", status: :letter_sent)
        create(:visa_letter_application, event: event, email: "rejected@example.com").tap { |app| app.reject!(by: admin, reason: "Duplicate", type: :hard) }

        expect {
          post admin_event_visa_letter_invitations_path(event),
            params: { emails: "in-review@example.com has-letter@example.com rejected@example.com" }
        }.to have_enqueued_mail(VisaLetterMailer, :invitation_to_apply).once

        expect(event.visa_letter_invitations.pluck(:email)).to eq([ "rejected@example.com" ])
        expect(flash[:alert]).to include("in-review@example.com (already has an application in review)",
          "has-letter@example.com (already has a letter: to correct it, invalidate it from their application)")
      end

      it "sends the same invitation again rather than a second one, as of now" do
        invitation = create(:visa_letter_invitation, event: event, email: "again@example.com", updated_at: 1.day.ago)

        expect {
          post admin_event_visa_letter_invitations_path(event), params: { emails: "again@example.com" }
        }.not_to change(VisaLetterInvitation, :count)
        expect(VisaLetterInvitation.last).to eq(invitation)
        expect(invitation.reload.updated_at).to be > 1.minute.ago
      end

      it "withdraws an unused invitation, but not one that's been used" do
        unused = create(:visa_letter_invitation, event: event)
        used = create(:visa_letter_invitation, event: event).tap(&:claim!)

        delete admin_event_visa_letter_invitation_path(event, unused)
        delete admin_event_visa_letter_invitation_path(event, used)

        expect(VisaLetterInvitation.exists?(unused.id)).to be(false)
        expect(VisaLetterInvitation.exists?(used.id)).to be(true)
      end
    end
  end

  it "is for the event's admins" do
    sign_in create(:user).tap { |user| create(:event_role_assignment, user: user, event: event, role: "ops") }

    post admin_event_visa_letter_invitations_path(event), params: { emails: "someone@example.com" }

    expect(VisaLetterInvitation.count).to eq(0)
  end
end
