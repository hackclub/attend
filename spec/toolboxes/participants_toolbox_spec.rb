require "rails_helper"

RSpec.describe ParticipantsToolbox, type: :toolbox do
  include ActiveJob::TestHelper

  let(:event) { create(:event) }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Fictional Client", redirect_uri: "https://client.example.com/callback")
  end

  before { Current.reset }
  after { Current.reset }

  def auth_for(role)
    @auths ||= {}
    @auths[role] ||= begin
      user = create(:event_role_assignment, event: event, user: create(:user), role: role).user
      token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: user.id,
        scopes: "participants:read participants:write")
      Toolchest::AuthContext.new(resource_owner: user, scopes: token.scopes_array, token: token)
    end
  end

  def call_as(role, tool, **params)
    Current.reset
    call_tool(tool, params: params.stringify_keys, as: auth_for(role))
    JSON.parse(tool_response.text) if tool_response.success?
  end

  describe "search" do
    it "pages through equally ranked matches, best first, without repeats" do
      people = Array.new(5) { create(:participant, legal_first_name: "Zephyrine", legal_last_name: "Quill") }
      people.each { |person| create(:participant_event, event: event, participant: person) }

      [ "zephyrine", "" ].each do |query|
        ids = []
        offset = 0
        while offset
          page = call_as("ops", "participants_search", query: query, event_id: event.id, limit: 2, offset: offset)
          expect(page["total"]).to eq(5)
          ids += page["participants"].map { |person| person["id"] }
          offset = page["next_offset"]
        end
        expect(ids).to match_array(people.map(&:id))
        expect(call_as("ops", "participants_search", query: query, event_id: event.id)["count"]).to eq(5)
      end
    end
  end

  describe "update" do
    it "refuses a date of birth it can't read instead of blanking it" do
      participant = create(:participant, date_of_birth: Date.new(2010, 4, 5))
      create(:participant_event, event: event, participant: participant)

      call_as("event_admin", "participants_update", participant_id: participant.id, date_of_birth: "2010-02-30")
      expect(tool_response).to be_error
      call_as("event_admin", "participants_update", participant_id: participant.id, date_of_birth: nil, preferred_name: "Mar")
      expect(tool_response).to be_success, tool_response.text
      expect(participant.reload).to have_attributes(date_of_birth: Date.new(2010, 4, 5), preferred_name: "Mar")
    end
  end

  describe "invite" do
    let(:invitee) { { event_id: event.id, email: " New.Person@Example.com ", first_name: "New", last_name: "Person" } }

    it "adds them to the event, emails them, and audits it without the invite link" do
      body = nil
      expect { body = call_as("event_admin", "participants_invite", **invitee, country: "GB", date_of_birth: "2010-01-02") }
        .to have_enqueued_mail(ParticipantMailer, :invitation).once
        .and change(AuditLog, :count).by(1)

      invitation = event.invitations.sole
      registration = event.participant_events.sole
      expect(body).to include("email_status" => "queued", "status" => "invited", "participant_event_id" => registration.id)
      expect(registration.participant).to have_attributes(email: "new.person@example.com", legal_first_name: "New",
        country_of_residence: "United Kingdom", date_of_birth: Date.new(2010, 1, 2))

      log = AuditLog.order(:created_at).last
      expect(log).to have_attributes(action: "record_create", record: registration, event: event)
      expect(tool_response.text + log.attributes.to_s).not_to include(invitation.token)
    end

    it "records without emailing while the event holds invitations" do
      event.update!(onboarding_invites_held: true)
      body = nil
      expect { body = call_as("event_admin", "participants_invite", **invitee) }.not_to have_enqueued_mail(ParticipantMailer, :invitation)

      expect(body).to include("email_status" => "held")
      expect(event.invitations.sole).to be_held
    end

    it "says nothing was sent while the event's or its series' email is paused" do
      event.update!(emails_paused: true)
      expect(call_as("event_admin", "participants_invite", **invitee)).to include("email_status" => "paused", "note" => /Not emailed/)

      event.update!(emails_paused: false, event_series: create(:event_series, emails_paused: true))
      expect(call_as("event_admin", "participants_invite", **invitee, email: "other@example.com")).to include("email_status" => "paused")

      perform_enqueued_jobs
      expect(ActionMailer::Base.deliveries.flat_map(&:to)).not_to include("new.person@example.com", "other@example.com")
    end

    it "refuses bad, banned, invited and registered addresses, emailing nobody" do
      create(:invitation, event: event, email: "invited@example.com")
      create(:participant_event, event: event, participant: create(:participant, email: "here@example.com"))
      allow(Ban).to receive(:banned?).and_call_original
      allow(Ban).to receive(:banned?).with("banned@example.com").and_return(true)

      expect {
        [ "", "not an email", "banned@example.com", "INVITED@example.com", "Here@example.com" ].each do |email|
          call_as("event_admin", "participants_invite", **invitee, email: email)
          expect(tool_response).to be_error, email
        end
        [ "soon", "2010-W01-1", "20100102", "2010-02-30" ].each do |date|
          call_as("event_admin", "participants_invite", **invitee, date_of_birth: date)
          expect(tool_response).to be_error, date
        end
      }.not_to have_enqueued_mail(ParticipantMailer, :invitation)
      expect(event.participant_events.count).to eq(1)
    end

    it "is for event admins, on events the connection can reach" do
      %w[ops limited safeguarding_lead read_only].each do |role|
        call_as(role, "participants_invite", **invitee)
        expect(tool_response).to be_error, role
      end
      call_as("event_admin", "participants_invite", **invitee, event_id: create(:event).id)
      expect(tool_response).to be_error

      McpConnectionSetting.create!(application: application, resource_owner_id: auth_for("event_admin").resource_owner.id.to_s)
        .narrow_events!([ create(:event).id ])
      call_as("event_admin", "participants_invite", **invitee)
      expect(tool_response).to be_error
      expect(Invitation.count).to eq(0)
    end
  end
end
