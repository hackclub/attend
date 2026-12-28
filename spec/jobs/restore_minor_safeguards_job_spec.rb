require "rails_helper"

RSpec.describe "Moving an event's start date back", type: :job do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:event) do
    create(:event, starts_at: Time.utc(2027, 3, 1, 9), ends_at: Time.utc(2027, 3, 3, 17), timezone: "UTC",
      travel_enabled: false, accommodation_enabled: false, freedom_waivers_enabled: false)
  end
  # 17 on the first of March, 18 by the first of September.
  let(:participant) { create(:participant, date_of_birth: Date.new(2009, 6, 1)) }
  let(:participant_event) { create(:participant_event, event: event, participant: participant) }

  def move_start(date)
    perform_enqueued_jobs(except: MailDeliveryJob) do
      event.update!(starts_at: Time.utc(date.year, date.month, date.day, 9), ends_at: Time.utc(date.year, date.month, date.day, 20))
    end
  end

  def register_as_adult
    move_start(Date.new(2027, 9, 1))
    participant_event.create_safeguarding_info!
    create(:consent, :signed, participant_event: participant_event, participant_signed_at: Time.current)
    complete_registration(participant_event)
    expect(participant_event).to be_complete
  end

  it "takes back what an adult gets by default when the start moves back and they are a minor again" do
    register_as_adult
    expect(participant_event.safeguarding_info).to have_attributes(can_leave_unaccompanied: true, freedom_waiver_granted: true)

    expect { move_start(Date.new(2027, 3, 1)) }
      .to have_enqueued_mail(ParticipantMailer, :information_needed).once

    participant_event.reload
    expect(participant_event.safeguarding_info).to have_attributes(can_leave_unaccompanied: false, freedom_waiver_granted: false)
    expect(participant_event.consent_of_type("waiver")).to be_pending
    expect(participant_event).to be_in_progress
  end

  it "takes back a waiver they signed alone even if it is linked to their guardian" do
    link = create(:guardian_participant_event, participant_event: participant_event)
    waiver = create(:consent, participant_event: participant_event, guardian_participant_event: link)
    move_start(Date.new(2027, 9, 1))
    client = instance_double(Docuseal::Client, get_template: {},
      create_submission: [ { "submission_id" => "12345", "slug" => "fictional-slug" } ])
    allow(Docuseal::Client).to receive(:for).and_return(client)
    allow(Docuseal::WaiverTemplate).to receive(:id_for_consent).and_return("1")
    DocusealJobs::CreateAdultWaiverJob.perform_now(waiver.id)
    waiver.reload.update!(status: :signed, signed_at: Time.current, participant_signed_at: Time.current)

    expect(client).to receive(:archive_submission).with("12345")
    move_start(Date.new(2027, 3, 1))

    expect(waiver.reload).to be_pending
    expect(waiver).to have_attributes(participant_signed_at: nil, guardian_participant_event: link)
  end

  it "keeps the waiver and freedom waiver their guardian signed before the start moved" do
    link = create(:guardian_participant_event, participant_event: participant_event)
    info = participant_event.create_safeguarding_info!(freedom_waiver_granted: true)
    waiver = create(:consent, :signed, participant_event: participant_event, guardian_participant_event: link, guardian_signed_at: Time.current)
    create(:consent, :freedom_waiver, :signed, participant_event: participant_event, guardian_participant_event: link)

    travel 1.day do
      move_start(Date.new(2027, 9, 1))
      info.reload.save!
      move_start(Date.new(2027, 3, 1))
    end

    expect(waiver.reload).to be_signed
    expect(info.reload).to have_attributes(can_leave_unaccompanied: false, freedom_waiver_granted: true)
  end

  it "doesn't bring back a freedom waiver their guardian turned down" do
    link = create(:guardian_participant_event, participant_event: participant_event)
    info = participant_event.create_safeguarding_info!(freedom_waiver_granted: false)
    create(:consent, :freedom_waiver, :signed, participant_event: participant_event, guardian_participant_event: link)

    travel 1.day do
      move_start(Date.new(2027, 9, 1))
      info.reload.save!
      expect(info).to be_freedom_waiver_granted
      move_start(Date.new(2027, 3, 1))
    end

    expect(info.reload).not_to be_freedom_waiver_granted
  end

  it "leaves people who were minors on both dates alone" do
    participant.update!(date_of_birth: Date.new(2011, 6, 1))
    info = participant_event.create_safeguarding_info!(can_leave_unaccompanied: true)
    move_start(Date.new(2027, 9, 1))
    move_start(Date.new(2027, 3, 1))

    expect(info.reload).to be_can_leave_unaccompanied
  end
end
