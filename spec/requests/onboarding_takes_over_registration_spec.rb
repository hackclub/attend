require "rails_helper"

# An event that invites or imports someone gets a participant of its own for
# them, holding only what it supplied. Opening onboarding moves the
# registration onto the record the person already has.
RSpec.describe "Onboarding someone an event invited", type: :request do
  include Devise::Test::IntegrationHelpers

  let(:event) { create(:event, name: "Example Summit", slug: "example-summit") }
  let(:user) { create(:user, email: "robin@example.com") }
  let(:own) do
    create(:participant, user: user, email: user.email, legal_first_name: "Robin", legal_last_name: "Vale",
      preferred_name: nil, date_of_birth: Date.new(2011, 6, 1), phone: "+12025550147")
  end
  let(:invited) do
    create(:participant, email: "Robin@example.com", legal_first_name: "Rob", legal_last_name: "Vail", preferred_name: "Bobbin",
      date_of_birth: Date.new(2008, 2, 3), phone: "+12025550199", slack_user_id: "U0TYPEDIN1")
  end
  let!(:registration) { create(:participant_event, participant: invited, event: event, status: :invited) }
  let!(:invitation) { create(:invitation, event: event, email: "robin@example.com", sent_at: 1.day.ago) }

  before do
    create(:participant_event, participant: own, event: create(:event), status: :complete)
    sign_in user
  end

  it "keeps their own details off the event's pages until they open it, and shows them from then on" do
    admin = create(:user)
    create(:event_role_assignment, user: admin, event: event, role: :event_admin)
    sign_in admin

    pages = [ admin_event_participant_path(event.slug, registration), history_admin_event_participant_path(event.slug, registration) ]
    pages.each do |page|
      get page
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Vail")
      [ "Vale", "555-0147", "5550147" ].each { |detail| expect(response.body).not_to include(detail) }
    end

    sign_in user
    get onboarding_path(invite: invitation.token)
    sign_in admin
    get pages.first

    expect(response.body).to include("Vale")
  end

  it "moves the registration onto their record, filling blanks and overwriting nothing" do
    expect { get onboarding_path(invite: invitation.token) }.to change(Participant, :count).by(-1)

    expect(response).to redirect_to(onboarding_welcome_path(event_id: event.id))
    expect(registration.reload).to have_attributes(participant: own, status: "in_progress")
    expect(invitation.reload).to be_accepted
    expect(own.reload).to have_attributes(
      legal_first_name: "Robin", legal_last_name: "Vale", preferred_name: "Bobbin",
      date_of_birth: Date.new(2011, 6, 1), phone: "+12025550147", slack_user_id: nil
    )
    expect(Participant.exists?(invited.id)).to be(false)
  end

  it "keeps the other details when an import gave them their guardian's phone number" do
    own.update!(phone: nil)
    guardian = create(:guardian, phone: "+12025550199")
    create(:guardian_participant_event, guardian: guardian, participant_event: registration)

    get onboarding_path(event_id: event.id)

    expect(registration.reload.participant).to eq(own)
    expect(own.reload).to have_attributes(phone: nil, preferred_name: "Bobbin")
    expect(guardian.reload.phone).to eq("+12025550199")
  end

  it "carries over what was recorded about them while it was waiting" do
    membership = SiblingMembership.create!(participant: invited, sibling_group: SiblingGroup.create!)
    log = EmailLog.create!(emailable: invited, event: event, to_address: "robin@example.com", from_address: "team@example.com",
      subject: "Welcome", mailer_class: "ParticipantMailer", mailer_action: "invitation")

    get onboarding_path(event_id: event.id)

    expect(own.reload.sibling_memberships).to eq([ membership ])
    expect(log.reload.emailable).to eq(own)
  end

  it "keeps them grouped with a sibling when the record it was on stays behind" do
    create(:participant_event, participant: invited, event: create(:event), status: :invited)
    sibling = create(:participant_event, event: event).participant
    group = SiblingGroup.create!
    [ invited, sibling ].each { |member| group.sibling_memberships.create!(participant: member) }

    get onboarding_path(event_id: event.id)

    expect(group.reload.participants).to contain_exactly(own, sibling)
  end

  it "leaves another event's invitation with the record it's on" do
    other = create(:participant_event, participant: invited, event: create(:event), status: :invited)

    get onboarding_path(event_id: event.id)

    expect(registration.reload.participant).to eq(own)
    expect(other.reload.participant).to eq(invited)
  end

  it "doesn't stop them when their own record wouldn't pass today's checks" do
    own.update_columns(phone: "call the office")

    get onboarding_path(event_id: event.id)

    expect(registration.reload.participant).to eq(own)
    expect(own.reload).to have_attributes(phone: "call the office", preferred_name: nil)
  end

  it "goes by the account's email, not the one on their record" do
    own.update_columns(email: "robin@example.com")
    user.update_columns(email: "someone.else@example.com")

    get onboarding_path(event_id: event.id)

    expect(response).to redirect_to(dashboard_path)
    expect(registration.reload.participant).to eq(invited)
  end

  it "never takes a registration that belongs to another account" do
    invited.update!(user: create(:user, email: "owner@example.com"))

    get onboarding_path(event_id: event.id)

    expect(registration.reload.participant).to eq(invited)
  end

  it "leaves it alone while the event is holding invitations" do
    event.update!(onboarding_invites_held: true)
    invitation.update_columns(sent_at: nil)

    get onboarding_path(event_id: event.id)

    expect(response).to redirect_to(dashboard_path)
    expect(flash[:alert]).to include("isn't open yet")
    expect(registration.reload.participant).to eq(invited)
  end

  it "leaves it alone once staff have withdrawn it" do
    registration.update_columns(status: "withdrawn")

    get onboarding_path(event_id: event.id)

    expect(response).to redirect_to(dashboard_path)
    expect(registration.reload.participant).to eq(invited)
    follow_redirect!
    expect(response.body).not_to include(invitation.token)
  end

  it "still gets them in from an expired link and from the dashboard" do
    invitation.update_columns(expires_at: 1.day.ago)

    get dashboard_path
    expect(response.body).to include("Example Summit", onboarding_path(event_id: event.id))

    get onboarding_path(invite: invitation.token)
    expect(response).to redirect_to(onboarding_welcome_path(event_id: event.id))
    expect(registration.reload.participant).to eq(own)
  end

  it "links someone with no record yet to the one the event made" do
    own.participant_events.destroy_all
    own.destroy!
    sign_in User.find(user.id)

    get onboarding_path(invite: invitation.token)

    expect(invited.reload.user).to eq(user)
    expect(registration.reload).to have_attributes(participant: invited, status: "in_progress")
  end

  it "lists it on the dashboard whatever became of the invitation, but not while it's held" do
    [ -> { invitation.update_columns(accepted_at: 1.day.ago) }, -> { invitation.destroy! } ].each do |change|
      change.call
      get dashboard_path
      expect(response.body).to include(onboarding_path(event_id: event.id))
    end

    event.update!(onboarding_invites_held: true)
    get dashboard_path
    expect(response.body).not_to include("Example Summit")
  end

  describe "when they have no record of their own yet" do
    let(:other_event) { create(:event, name: "Second Summit") }
    let(:newcomer) { create(:user, email: "newcomer@example.com", oidc_claims: { "given_name" => "Nova", "family_name" => "Quill", "birthdate" => "2010-04-05" }) }
    let(:imported) { create(:participant, email: newcomer.email, legal_first_name: "Unknown", legal_last_name: "Unknown", date_of_birth: nil, phone: nil) }
    let!(:unopened) { create(:participant_event, participant: imported, event: event, status: :invited) }

    before { sign_in newcomer }

    def event_admin_sees
      admin = create(:user)
      create(:event_role_assignment, user: admin, event: event, role: :event_admin)
      sign_in admin
      get admin_event_participant_path(event.slug, unopened)
      expect(response).to have_http_status(:ok)
      sign_in newcomer
      response.body
    end

    it "keeps what they enter for one event from another that invited them, until they open that one" do
      create(:invitation, event: other_event, email: newcomer.email, sent_at: 1.day.ago)

      get onboarding_path(event_id: other_event.id)
      expect(response).to redirect_to(onboarding_welcome_path(event_id: other_event.id))

      expect(newcomer.reload.participant).to have_attributes(legal_first_name: "Nova", date_of_birth: Date.new(2010, 4, 5))
      expect(unopened.reload.participant).to eq(imported)
      expect(imported.reload).to have_attributes(user_id: nil, legal_last_name: "Unknown", date_of_birth: nil)
      expect(event_admin_sees).not_to include("Quill")

      get onboarding_path(event_id: event.id)
      expect(unopened.reload.participant).to eq(newcomer.participant)
      expect(event_admin_sees).to include("Quill")
    end

    it "does so when both events put them on the roster, on one record or two, and staff reinstated one" do
      unopened.update_columns(status: "in_progress")
      shared = create(:participant_event, participant: imported, event: other_event, status: :invited)

      get onboarding_path(event_id: other_event.id)

      expect(shared.reload.participant).to eq(newcomer.reload.participant)
      expect(unopened.reload.participant).to eq(imported)
      expect(event_admin_sees).not_to include("Quill")
    end

    it "gives them back a record they had started on, leaving unopened registrations behind" do
      started = create(:participant_event, participant: imported, event: other_event, status: :in_progress, onboarding_step: 2)

      get onboarding_path(event_id: other_event.id)

      expect(imported.reload.user).to eq(newcomer)
      expect(started.reload.participant).to eq(imported)
      expect(unopened.reload.participant).to have_attributes(user_id: nil, email: newcomer.email, date_of_birth: nil)
      expect(event_admin_sees).not_to include("Quill")
    end

    it "doesn't give a held event anything when they try to open it" do
      event.update!(onboarding_invites_held: true)

      get onboarding_path(event_id: event.id)

      expect(response).to redirect_to(dashboard_path)
      expect(imported.reload).to have_attributes(user_id: nil, legal_last_name: "Unknown")
    end
  end

  it "doesn't tell someone holding the link how old the invited person is" do
    sign_out user

    pages = [ 15, 30 ].map do |age|
      Participant.where(id: [ own.id, invited.id ]).update_all(date_of_birth: age.years.ago.to_date)
      get onboarding_path(invite: invitation.token)
      Nokogiri::HTML(response.body).css("li").map { |item| item.text.squish }
    end

    expect(pages.first).to include(a_string_starting_with("Your guardian contact details if you will be under 18"))
    expect(pages.uniq.size).to eq(1)
  end
end
