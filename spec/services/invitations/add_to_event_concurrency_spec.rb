require "rails_helper"

# Two connections have to see each other's rows, so these commit for real and
# clean up after themselves.
RSpec.describe Invitations::AddToEvent, "under concurrent requests" do
  include ActiveJob::TestHelper

  self.use_transactional_tests = false

  let!(:event) { create(:event, slug: "concurrent-invites-#{SecureRandom.hex(8)}") }

  after do
    clear_enqueued_jobs
    registrations = ParticipantEvent.where(event: event).to_a
    invitations = Invitation.where(event: event).to_a
    people = Participant.where(id: registrations.map(&:participant_id)).to_a
    records = [ *registrations, *invitations, *people, event ]
    records.each(&:destroy!)
    PaperTrail::Version.where(item_id: records.map(&:id)).delete_all
  end

  it "invites the person once, however the address is written" do
    # Long enough between the checks and the insert for the other request to
    # get through its own checks, if nothing made it wait.
    allow(Invitation).to receive(:issue!).and_wrap_original do |original, **args|
      sleep 0.3
      original.call(**args)
    end

    ready = Queue.new
    release = Queue.new
    threads = [ "new.person@example.com", " New.Person@Example.com" ].map do |email|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          release.pop
          described_class.call(event: Event.find(event.id), email: email)
        end
      end
    end
    2.times { ready.pop }
    2.times { release << true }
    results = threads.map(&:value)

    expect(results.map(&:status)).to contain_exactly(:created, :conflict)
    expect(event.invitations.count).to eq(1)
    expect(event.participant_events.count).to eq(1)
    expect(enqueued_jobs.count { |job| job["arguments"].first(2) == %w[ParticipantMailer invitation] }).to eq(1)
  end
end
