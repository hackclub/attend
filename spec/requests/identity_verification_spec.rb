require "rails_helper"

# Events require participants to verify their identity with Hack Club Auth
# before submitting, unless a global admin turns that off for the event.
RSpec.describe "Requiring identity verification", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, identity_verification_required: nil, travel_enabled: false, accommodation_enabled: false) }
  let(:claims) { { "verification_status" => "needs_submission", "slack_id" => "U0EXAMPLE1" } }
  let(:user) { create(:user, hack_club_account_id: "ident!robin", oidc_claims: claims) }
  let(:participant) { create(:participant, user: user, email: user.email, date_of_birth: 18.years.ago - 1.month) }
  let!(:registration) do
    create(:participant_event, participant: participant, event: event, status: :in_progress, onboarding_step: 99)
  end

  before { allow(Setting).to receive(:waiver_sending_paused?).and_return(true) }

  def stub_check(result, status: 200)
    stub_request(:get, HackClubAuth::Verification::CHECK_URL).with(query: { idv_id: "ident!robin" })
      .to_return(status: status, body: { result: result }.to_json)
  end

  it "is on unless it has been turned off" do
    expect(Event.new).to be_identity_verification_required
    expect(Event.new(identity_verification_required: "1")).to be_identity_verification_required
    expect(Event.new(identity_verification_required: "0")).not_to be_identity_verification_required
  end

  describe "Attend's own form" do
    let(:review_path) { onboarding_step_path(step: "review", event_id: event.id) }

    before do
      registration.emergency_contacts.create!(name: "Ada Example", phone: "+14155550199", relationship: "Parent")
      sign_in user
    end

    def submit
      post complete_onboarding_path(event_id: event.id), params: { code_of_conduct_accepted: "1", code_of_conduct_signature: "Robin" }
    end

    {
      "needs_submission" => "Please verify your identity", "not_found" => "Please verify your identity",
      "pending" => "still reviewing", "rejected" => "couldn't verify your identity", "something_new" => "couldn't check"
    }.each do |result, message|
      it "refuses to submit when Hack Club Auth says #{result}" do
        stub_check(result)

        submit

        expect(response).to redirect_to(review_path)
        expect(flash[:alert]).to include(message)
        expect(registration.reload.code_of_conduct_accepted_at).to be_nil
      end
    end

    it "refuses to submit when Hack Club Auth can't be reached" do
      stub_request(:get, %r{\Ahttps://auth\.hackclub\.com[:/]}).to_timeout

      submit

      expect(flash[:alert]).to include("couldn't check")
      expect(registration.reload.code_of_conduct_accepted_at).to be_nil
    end

    %w[verified_eligible verified_but_over_18].each do |result|
      it "accepts someone verified since they signed in (#{result}), and remembers it" do
        stub_check(result)

        submit

        expect(registration.reload.code_of_conduct_accepted_at).to be_present
        expect(user.reload.oidc_claims).to eq(claims.merge("verification_status" => "verified"))
      end
    end

    it "doesn't ask Hack Club Auth about someone already known to be verified" do
      user.update!(oidc_claims: { "verification_status" => "verified" })

      submit

      expect(registration.reload.code_of_conduct_accepted_at).to be_present
      expect(a_request(:get, %r{\Ahttps://auth\.hackclub\.com[:/]})).not_to have_been_made
    end

    it "doesn't ask when the event doesn't require it" do
      event.update!(identity_verification_required: false)

      submit

      expect(registration.reload.code_of_conduct_accepted_at).to be_present
      expect(a_request(:get, %r{\Ahttps://auth\.hackclub\.com[:/]})).not_to have_been_made
    end

    it "says so on the welcome and review screens, with where to verify" do
      stub_check("needs_submission")

      [ onboarding_welcome_path(event_id: event.id), review_path ].each do |page|
        get page
        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Verify with Hack Club Auth", HackClubAuth::Verification::VERIFY_URL)
      end
    end

    it "shows a review under way without asking them to verify again" do
      stub_check("pending")

      get review_path

      expect(response.body).to include("Your identity is being reviewed")
      expect(response.body).not_to include(HackClubAuth::Verification::VERIFY_URL)
    end

    it "shows nothing to someone verified" do
      stub_check("verified_eligible")

      get review_path

      expect(response.body).not_to include("identity-verification-heading")
    end
  end

  describe "the guardian's part" do
    include ActiveJob::TestHelper

    let(:participant) { create(:participant, user: user, email: user.email, date_of_birth: 15.years.ago) }
    let(:gpe) { create(:guardian_participant_event, participant_event: registration) }

    def portal
      get guardian_portal_path(token: gpe.live_invite_token!)
      response
    end

    %w[needs_submission pending rejected].each do |result|
      it "keeps the portal shut while Hack Club Auth says #{result}" do
        stub_check(result)

        expect(portal).to have_http_status(:forbidden)
        expect(response.body).to include("Your part isn't open yet")

        patch guardian_portal_update_step_path(token: gpe.live_invite_token!, step: "details"), params: { guardian: { city: "Boston" } }
        expect(response).to have_http_status(:forbidden)
        expect(gpe.reload).to be_pending
      end
    end

    it "opens the portal once they're verified" do
      stub_check("verified_eligible")

      expect(portal).to have_http_status(:ok)
    end

    it "opens the portal when the event doesn't require it, or they had already submitted" do
      event.update!(identity_verification_required: false)
      expect(portal).to have_http_status(:ok)

      event.update!(identity_verification_required: true)
      registration.update!(code_of_conduct_accepted_at: Time.current)
      expect(portal).to have_http_status(:ok)
      expect(a_request(:get, %r{\Ahttps://auth\.hackclub\.com[:/]})).not_to have_been_made
    end

    it "sends no invitation or fresh link, and leaves the guardian uninvited" do
      stub_check("needs_submission")
      gpe.update!(invite_token_sent_at: nil)

      expect {
        GuardianMailer.invitation(guardian_participant_event: gpe).deliver_now
        GuardianMailer.fresh_link(guardian_participant_event: gpe).deliver_now
      }.not_to change(ActionMailer::Base.deliveries, :count)
      expect(gpe.reload.invite_token_sent_at).to be_nil
    end

    it "won't send an invitation from the dashboard before they've submitted" do
      gpe
      sign_in user

      expect { post dashboard_resend_guardian_invite_path(registration) }
        .not_to have_enqueued_mail(GuardianMailer, :invitation)
      expect(flash[:alert]).to include("once you submit")
    end

    it "won't let staff resend the invite or copy a portal link" do
      stub_check("needs_submission")
      gpe
      sign_in create(:user, global_role: "global_admin")
      get select_admin_event_path(slug: event.slug)

      expect {
        post resend_guardian_invite_admin_event_participant_path(event, registration, guardian_participant_event_id: gpe.id)
      }.not_to have_enqueued_mail(GuardianMailer, :invitation)
      expect(flash[:alert]).to include("has to verify their identity")

      post guardian_portal_link_admin_event_participant_path(event, registration, guardian_participant_event_id: gpe.id)
      expect(flash[:alert]).to include("has to verify their identity")
      expect(gpe.reload.invite_token).to be_nil
    end

    it "doesn't have DocuSeal email the guardian about a document they both sign" do
      document = create(:custom_document, event: event, signer_type: "participant_and_guardian")
      consent = registration.consents.create!(consent_type: :custom_document, custom_document: document, guardian_participant_event: gpe)
      client = instance_double(Docuseal::Client, get_template: { "submitters" => [ { "name" => "Attendee" }, { "name" => "Guardian" } ], "fields" => [] })
      allow(Docuseal::Client).to receive(:for).and_return(client)
      emails = []
      allow(client).to receive(:create_submission) do |submitters:, **|
        emails << submitters.last[:send_email]
        submitters.map { |s| { "role" => s[:role], "slug" => "slug", "submission_id" => 1 } }
      end

      stub_check("needs_submission")
      DocusealJobs::CreateCustomDocumentJob.perform_now(consent.id)
      consent.reload.update!(docuseal_envelope_id: nil, status: :pending)
      stub_check("verified_eligible")
      DocusealJobs::CreateCustomDocumentJob.perform_now(consent.id)

      expect(emails).to eq([ false, true ])
    end

    it "gives the participant nothing to submit on the review screen, and says why" do
      stub_check("needs_submission")
      gpe
      sign_in user

      get onboarding_step_path(step: "review", event_id: event.id)

      expect(response.body).to include("We won't invite your parent or guardian until", "Check again")
      expect(response.body).not_to include("Submit Registration")
    end
  end

  describe "the Registration API" do
    let(:headers) { { "Authorization" => "Bearer #{RegistrationToken.generate_for(registration, user: user).token}" } }

    def json = JSON.parse(response.body)

    before do
      registration.emergency_contacts.create!(name: "Ada Example", phone: "+14155550199", relationship: "Parent")
      participant.update!(tshirt_size: "M")
      put api_v1_registration_health_path, headers: headers, as: :json, params: { health: {
        medical: { section_response: "nothing_to_add" }, dietary: { section_response: "nothing_to_add" },
        accessibility: { section_response: "nothing_to_add" }
      } }
    end

    around do |example|
      WebMock.stub_request(:get, HackClubAuth::Verification::CHECK_URL).with(query: { idv_id: "ident!robin" })
        .to_return(body: { result: "needs_submission" }.to_json)
      example.run
    end

    it "sends them to verify, and refuses to submit until they have" do
      get api_v1_registration_path, headers: headers
      expect(json["registration"]).to include("can_submit" => false, "next_action" => "verify_identity",
        "identity_verification" => { "status" => "needs_submission", "url" => HackClubAuth::Verification::VERIFY_URL })

      post api_v1_registration_submit_path, headers: headers, as: :json, params: { code_of_conduct_accepted: true, signature: "Robin" }
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json).to include("code" => "identity_unverified", "verification_status" => "needs_submission",
        "verification_url" => HackClubAuth::Verification::VERIFY_URL)
      expect(registration.reload.code_of_conduct_accepted_at).to be_nil

      stub_check("verified_eligible")
      get api_v1_registration_path, headers: headers
      expect(json["registration"]).to include("can_submit" => true, "next_action" => "submit")

      post api_v1_registration_submit_path, headers: headers, as: :json, params: { code_of_conduct_accepted: true, signature: "Robin" }
      expect(response).to have_http_status(:ok)
      expect(json.dig("registration", "identity_verification")).to be_nil
    end

    it "leaves it out when the event doesn't require it" do
      event.update!(identity_verification_required: false)

      get api_v1_registration_path, headers: headers

      expect(json["registration"]).to include("can_submit" => true, "next_action" => "submit", "identity_verification" => nil)
    end
  end

  describe "the setting" do
    let(:label) { "Require identity verification" }

    it "can be turned off and on again by a global admin" do
      sign_in create(:user, global_role: "global_admin")
      get select_admin_event_path(slug: event.slug)

      get features_admin_event_path(event)
      expect(response.body).to include(label)
      box = Nokogiri::HTML(response.body).at_css("input[type=checkbox][name='event[identity_verification_required]']")
      expect(box["checked"]).to be_present

      patch admin_event_path(event), params: { tab: "features", event: { identity_verification_required: "0" } }
      expect(event.reload).not_to be_identity_verification_required

      patch admin_event_path(event), params: { tab: "features", event: { identity_verification_required: "1" } }
      expect(event.reload).to be_identity_verification_required
    end

    it "is hidden from an event admin, and ignored if they send it anyway" do
      event_admin = create(:user)
      event.event_role_assignments.create!(user: event_admin, role: "event_admin")
      sign_in event_admin
      get select_admin_event_path(slug: event.slug)

      get features_admin_event_path(event)
      expect(response.body).not_to include(label)

      patch admin_event_path(event), params: { tab: "features", event: { identity_verification_required: "0", groups_enabled: "1" } }
      expect(event.reload).to be_identity_verification_required
      expect(event).to be_groups_enabled
    end
  end
end
