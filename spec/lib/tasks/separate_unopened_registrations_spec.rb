require "rails_helper"
require "rake"

RSpec.describe "participants:separate_unopened_registrations" do
  before(:all) { Rails.application.load_tasks unless Rake::Task.task_defined?("participants:separate_unopened_registrations") }

  let(:user) { create(:user, email: "robin@example.com") }
  let(:own) { create(:participant, user: user, email: user.email, legal_first_name: "Robin", legal_last_name: "Vale") }
  let!(:started) { create(:participant_event, participant: own, status: :in_progress) }
  let!(:unopened) { create(:participant_event, participant: own, status: :invited) }

  def run(apply:)
    previous = ENV["APPLY"]
    ENV["APPLY"] = apply ? "1" : nil
    expect { Rake::Task["participants:separate_unopened_registrations"].execute }.to output.to_stdout
  ensure
    ENV["APPLY"] = previous
  end

  it "only reports on a dry run" do
    run(apply: false)

    expect(unopened.reload.participant).to eq(own)
  end

  it "moves a registration nobody has opened onto a record with only their name and email" do
    2.times { run(apply: true) }

    expect(started.reload.participant).to eq(own)
    expect(unopened.reload.participant).to have_attributes(
      user_id: nil, email: "robin@example.com", legal_first_name: "Robin", legal_last_name: "Vale", date_of_birth: nil, phone: nil
    )
    expect(Participant.where(email: "robin@example.com").count).to eq(2)
  end

  it "keeps it on the person's dashboard when there's no invitation to follow" do
    run(apply: true)

    expect(own.reload.registrations_to_open).to eq([ unopened ])
  end

  describe "with a sibling at the event" do
    let(:sibling) { create(:participant_event, event: unopened.event).participant }
    let!(:group) do
      SiblingGroup.create!.tap { |group| [ own, sibling ].each { |member| group.sibling_memberships.create!(participant: member) } }
    end

    it "keeps them grouped there, as a group the event's staff can still change" do
      2.times { run(apply: true) }

      expect(SiblingGroup.for_event(unopened.event)).to eq([ group ])
      expect(group.reload.participants).to contain_exactly(unopened.reload.participant, sibling)
      expect(group.reaches_beyond?(unopened.event)).to be(false)
    end

    it "keeps them grouped at another event they share as well" do
      create(:participant_event, participant: sibling, event: started.event)

      run(apply: true)

      expect(SiblingGroup.for_event(unopened.event)).to eq([ group ])
      expect(SiblingGroup.for_event(started.event)).to eq([ group ])
      expect(group.reload.participants_at(started.event)).to contain_exactly(own, sibling)
      expect(group.participants_at(unopened.event)).to contain_exactly(unopened.reload.participant, sibling)
    end

    it "leaves a group with nobody else at the event on their own record" do
      elsewhere = SiblingGroup.create!
      [ own, create(:participant_event, event: started.event).participant ].each { |member| elsewhere.sibling_memberships.create!(participant: member) }

      run(apply: true)

      expect(own.reload.sibling_groups).to eq([ elsewhere ])
      expect(unopened.reload.participant.sibling_groups).to eq([ group ])
    end
  end

  it "leaves the first event of someone without an account where it is" do
    imported = create(:participant, email: "ash@example.com")
    first = create(:participant_event, participant: imported, status: :invited, created_at: 3.days.ago)
    second = create(:participant_event, participant: imported, status: :invited, created_at: 1.day.ago)

    run(apply: true)

    expect(first.reload.participant).to eq(imported)
    expect(second.reload.participant).not_to eq(imported)
  end

  it "leaves one staff ended after it was started, and one the person couldn't get back to" do
    started.set_by_staff!("withdrawn")
    own.update_columns(email: "typo@example.com")

    run(apply: true)

    expect([ started, unopened ].map { |registration| registration.reload.participant }).to all(eq(own))
  end
end
