require "rails_helper"

# The email and phone on a guardian row open every registration it is linked
# to in the portal center, while a portal link is issued for just one.
RSpec.describe "Changing contact details in the guardian portal", type: :request do
  include ActiveJob::TestHelper

  let(:guardian) { create(:guardian, :with_address, email: "parent@example.com", phone: "+12025550123") }
  let(:link) { create(:guardian_participant_event, guardian: guardian) }
  let(:token) { link.generate_invite_token! }

  def submit(changes, step: true)
    details = { legal_first_name: "Jane", legal_last_name: "Guardian", email: "parent@example.com", phone: "+1 202 555 0123" }.merge(changes)
    path = step ? guardian_portal_update_step_path(token: token, step: "details") : guardian_invite_path(token: token)
    patch path, params: { guardian: details, relationship: "Parent" }
  end

  context "when another registration uses the same guardian" do
    before { create(:guardian_participant_event, guardian: guardian) }

    it "refuses a new email or phone, on the details step and the older update" do
      [ true, false ].each do |step|
        [ { email: "new@example.com" }, { phone: "+12025550188" } ].each do |change|
          submit(change, step: step)

          expect(response).to have_http_status(:unprocessable_content)
          expect(guardian.reload).to have_attributes(email: "parent@example.com", phone: "+12025550123")
        end
      end
    end

    it "still saves everything else, and shows the contact fields as read-only" do
      submit({ legal_first_name: "Janet", city: "Shelbyville" })

      expect(response).to redirect_to(guardian_portal_path(token: token))
      expect(guardian.reload).to have_attributes(legal_first_name: "Janet", city: "Shelbyville")

      get guardian_portal_step_path(token: token, step: "details")
      email = Nokogiri::HTML(response.body).at_css("input[name='guardian[email]']")
      expect(email["readonly"]).to be_present
      expect(response.body).to include("also used for another registration")
    end

    it "lets a guardian with no phone on file add one" do
      guardian.update!(phone: nil)

      submit({ phone: "+12025550188" })

      expect(guardian.reload.phone).to eq("+12025550188")
    end
  end

  it "saves a new contact when only this registration uses it, and tells the old address" do
    expect { submit({ email: "new@example.com", phone: "+12025550188" }) }
      .to have_enqueued_mail(GuardianMailer, :contact_details_changed)
      .with(guardian_participant_event: link, email: "parent@example.com", changed: %w[email phone])

    expect(guardian.reload).to have_attributes(email: "new@example.com", phone: "+12025550188")

    mail = GuardianMailer.contact_details_changed(guardian_participant_event: link, email: "parent@example.com", changed: %w[email phone])
    expect(mail.to).to eq([ "parent@example.com" ])
    expect(mail.text_part.body.decoded).to include("email address and phone number")
    expect(mail.to_s).not_to include("new@example.com", "0188", token)
  end

  it "sends nothing when the contact details stay the same" do
    expect { submit({ city: "Shelbyville" }) }.not_to have_enqueued_mail(GuardianMailer, :contact_details_changed)
  end
end
