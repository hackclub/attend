require "rails_helper"
require "rake"

RSpec.describe "Which event staff a new support conversation goes to" do
  let(:phone) { "+14155550111" }
  let(:event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:other_event) { create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now) }
  let(:past_event) { create(:event, starts_at: 4.weeks.ago, ends_at: 2.weeks.ago, registration_open_at: 6.weeks.ago, registration_close_at: 5.weeks.ago) }

  def person(model, name, phone: nil)
    model.create!(legal_first_name: name, legal_last_name: "Example", email: "#{name.downcase}@example.com", phone: phone)
  end

  def register(participant, event, status: "in_progress", onboarding_step: 1)
    create(:participant_event, participant: participant, event: event, status: status, onboarding_step: onboarding_step)
  end

  def sms(from: phone)
    Support::ProcessIncomingTwilioMessage.call(
      "From" => from, "To" => "+18005550100", "Body" => "Hello", "MessageSid" => "SM#{SecureRandom.hex(4)}", "NumMedia" => "0"
    )
  end

  def signal
    Support::ProcessIncomingSignalMessage.call("from" => phone, "to" => "+18005550100", "body" => "Hello", "messageSid" => "SIG1")
  end

  def openable_by?(ticket, staffed_event)
    user = create(:user)
    EventRoleAssignment.create!(user: user, event: staffed_event, role: "ops")
    shown = TicketPolicy.new(user, ticket).show?
    expect(TicketPolicy::Scope.new(user, Ticket).resolve.exists?(ticket.id)).to eq(shown)
    shown
  end

  it "links the ticket when the sender is at one current event" do
    participant = person(Participant, "Sam", phone: phone)
    register(participant, event)
    register(participant, past_event)

    [ sms, signal ].each do |ticket|
      expect(ticket.reload).to have_attributes(event: event, subject: participant)
      expect(openable_by?(ticket, event)).to be(true)
      expect(openable_by?(ticket, other_event)).to be(false)
    end
  end

  it "places a guardian by the participants they're linked to" do
    guardian = person(Guardian, "Pat", phone: phone)
    registration = register(person(Participant, "Mika"), event)
    GuardianParticipantEvent.create!(guardian: guardian, participant_event: registration, relationship: "parent")

    expect(sms.reload).to have_attributes(event: event, subject: guardian)
  end

  it "goes to staff of each event when the sender is at several" do
    participant = person(Participant, "Sam", phone: phone)
    register(participant, event)
    register(participant, other_event)
    unrelated = create(:event, starts_at: 1.week.from_now, ends_at: 2.weeks.from_now)

    ticket = sms.reload

    expect(ticket.event).to be_nil
    expect(openable_by?(ticket, event)).to be(true)
    expect(openable_by?(ticket, other_event)).to be(true)
    expect(openable_by?(ticket, unrelated)).to be(false)
  end

  it "goes to a past event's staff when that is all we know the sender from" do
    register(person(Participant, "Sam", phone: phone), past_event)

    ticket = sms.reload

    expect(openable_by?(ticket, past_event)).to be(true)
    expect(openable_by?(ticket, event)).to be(false)
  end

  it "doesn't let an unanswered invitation outweigh an event the sender signed up for" do
    participant = person(Participant, "Sam", phone: phone)
    register(participant, event)
    register(participant, other_event, status: "invited", onboarding_step: 0)

    expect(sms.reload.event).to eq(event)
  end

  it "still counts an invitation as unanswered after staff withdraw and reinstate it" do
    participant = person(Participant, "Sam", phone: phone)
    register(participant, event)
    invitation = register(participant, other_event, status: "invited", onboarding_step: 0)
    invitation.update!(status: "withdrawn")
    invitation.reinstate!(actor: create(:user))
    expect(invitation.reload).to be_in_progress

    ticket = sms.reload

    expect(ticket.event).to eq(event)
    expect(openable_by?(ticket, other_event)).to be(false)
  end

  describe "when the sender has opened an invitation but not pressed Start", type: :request do
    include Devise::Test::IntegrationHelpers

    let(:participant) do
      person(Participant, "Sam", phone: phone).tap { |sam| sam.update!(user: create(:user, email: sam.email)) }
    end
    let!(:invitation) { register(participant, event, status: "invited", onboarding_step: 0) }

    def open_onboarding
      sign_in participant.user
      get onboarding_path(event_id: event.id)
      expect(invitation.reload).to be_in_progress
      expect(invitation).not_to be_opened_by_participant
    end

    it "goes to that event only, not a past one as well" do
      register(participant, past_event)
      open_onboarding

      ticket = sms.reload

      expect(ticket.event).to eq(event)
      expect(openable_by?(ticket, past_event)).to be(false)
    end

    it "goes to that event as well as another current one" do
      register(participant, other_event)
      open_onboarding

      ticket = sms.reload

      expect(openable_by?(ticket, event)).to be(true)
      expect(openable_by?(ticket, other_event)).to be(true)
    end

    it "still counts after staff withdraw and reinstate it" do
      register(participant, past_event)
      open_onboarding
      invitation.update!(status: "withdrawn")
      invitation.reinstate!(actor: create(:user))

      expect(sms.reload.event).to eq(event)
    end
  end

  it "counts a registration in progress from before status history was kept" do
    participant = person(Participant, "Sam", phone: phone)
    register(participant, past_event)
    register(participant, event, onboarding_step: 0).registration_transitions.delete_all

    expect(sms.reload.event).to eq(event)
  end

  it "names the person at the ticket's event when a number is shared" do
    register(person(Participant, "Noor", phone: phone), past_event)
    here = person(Participant, "Mika", phone: phone)
    register(here, event)

    expect(sms.reload).to have_attributes(event: event, subject: here)
  end

  it "leaves a sender we can't place in the shared queue" do
    person(Participant, "Sam", phone: phone)

    ticket = sms.reload

    expect(ticket.event).to be_nil
    expect(openable_by?(ticket, event)).to be(true)
    expect(openable_by?(ticket, other_event)).to be(true)
  end

  it "keeps the sender's events when tickets are merged" do
    target = Ticket.create!(phone_number: phone, channel: "sms", status: "open")
    source = Ticket.create!(phone_number: phone, channel: "signal", status: "open", sender_event_ids: [ event.id ])

    Support::MergeTickets.call(source: source, target: target, user: create(:user))

    expect(openable_by?(target.reload, event)).to be(true)
    expect(openable_by?(target, other_event)).to be(false)
  end

  def backfill
    Rails.application.load_tasks unless Rake::Task.task_defined?("backfill:ticket_sender_events")
    Rake::Task["backfill:ticket_sender_events"].reenable
    expect { Rake::Task["backfill:ticket_sender_events"].invoke }.to output(/Done/).to_stdout
  end

  it "keeps an older linked ticket out of the shared queue if it loses its event" do
    participant = person(Participant, "Sam", phone: phone)
    register(participant, event)
    register(participant, past_event)
    unlinked = Ticket.create!(phone_number: phone, channel: "sms", status: "open", event: event)
    orphaned = Ticket.create!(phone_number: phone, channel: "signal", status: "open", event: past_event)
    backfill

    unlinked.reload.update!(event: nil)
    past_event.destroy!

    expect(openable_by?(unlinked, event)).to be(true)
    expect(openable_by?(unlinked, other_event)).to be(false)
    expect(orphaned.reload.event_id).to be_nil
    expect(openable_by?(orphaned, other_event)).to be(false)
  end

  it "can take older tickets out of the shared queue" do
    register(person(Participant, "Sam", phone: phone), event)
    known = Ticket.create!(phone_number: phone, channel: "sms", status: "closed")
    unknown = Ticket.create!(phone_number: "+14155550122", channel: "sms", status: "open")

    2.times { backfill }

    expect(openable_by?(known.reload, event)).to be(true)
    expect(openable_by?(known, other_event)).to be(false)
    expect(openable_by?(unknown.reload, other_event)).to be(true)
  end
end
