require "rails_helper"

RSpec.describe InitiateEmergencyIncidentCallsJob do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, name: "Example Camp", starts_at: 1.day.ago, ends_at: 1.day.from_now) }
  let(:calls) { double("Twilio calls", create: true) }

  before do
    responders = [ "+14155550101", "+14155550102" ].map do |phone|
      create(:user, global_role: "global_admin", incident_reports_access: true, oidc_claims: { "phone_number" => phone })
    end
    Setting.incident_reports_responder_user_ids = responders.map(&:id)
    Setting.twilio_enabled = true
    Setting.twilio_from_number = "+14155550100"
    allow(Rails.application.credentials).to receive(:dig).and_call_original
    allow(Rails.application.credentials).to receive(:dig).with(:twilio, :account_sid).and_return("ACtest")
    allow(Rails.application.credentials).to receive(:dig).with(:twilio, :auth_token).and_return("test-token")
    allow(Twilio::REST::Client).to receive(:new).and_return(double("Twilio client", calls: calls))
  end

  def emergency(**attrs)
    create(:incident_report, event: event, priority: "s0", **attrs)
  end

  it "rings every responder about a report at once" do
    described_class.perform_now(emergency.id)

    expect(calls).to have_received(:create).twice
  end

  it "rings once for reports that come in together, after the first" do
    first, second, third = Array.new(3) { emergency }

    freeze_time do
      described_class.perform_now(first.id)
      expect(calls).to have_received(:create).twice

      # Both were on file by then, so the first round covered them.
      described_class.perform_now(second.id)
      described_class.perform_now(third.id)
      expect(calls).to have_received(:create).twice
      expect(first.reload.reports_rung_together).to contain_exactly(second, third)
    end
  end

  it "holds a report that comes in just after a round for the next one, and never drops it" do
    described_class.perform_now(emergency.id)
    late, later = nil

    travel 30.seconds do
      late = emergency
      expect { described_class.perform_now(late.id) }.to have_enqueued_job(described_class).with(late.id, 1)
      expect(calls).to have_received(:create).twice
      later = emergency
      described_class.perform_now(later.id)
    end

    travel 3.minutes do
      described_class.perform_now(late.id)
      described_class.perform_now(later.id)

      expect(calls).to have_received(:create).exactly(4).times
      expect(late.reload.reports_rung_together).to eq([ later ])
    end
  end

  it "doesn't hold the next report back when no call could be placed" do
    response = double(status_code: 400, body: { "code" => 21211, "message" => "Failed" })
    allow(calls).to receive(:create).and_raise(Twilio::REST::RestError.new("Error 21211", response))
    described_class.perform_now(emergency.id)

    allow(calls).to receive(:create).and_return(true)
    expect { described_class.perform_now(emergency.id) }.not_to have_enqueued_job(described_class)
    expect(calls).to have_received(:create).exactly(4).times
  end

  it "rings the other phones when the connection drops on one, first or later" do
    [ "+14155550101", "+14155550102" ].each do |dropped|
      rung = []
      allow(calls).to receive(:create) do |to:, **|
        raise Twilio::REST::TwilioError, "connection dropped" if to == dropped

        rung << to
      end
      report = emergency

      IncidentReport.where.not(id: report.id).update_all(emergency_calls_placed_at: 1.hour.ago)
      expect { described_class.perform_now(report.id) }.not_to have_enqueued_job(described_class)
      expect(rung).to eq([ "+14155550101", "+14155550102" ] - [ dropped ])
    end
  end

  it "tries again for every report waiting when nobody could be rung" do
    first, second = Array.new(2) { emergency }
    allow(calls).to receive(:create).and_raise(Twilio::REST::TwilioError.new("connection dropped"))

    expect { described_class.perform_now(first.id) }.to have_enqueued_job(described_class).with(first.id, 2)
    expect([ first, second ].map { |r| r.reload.emergency_calls_placed_at }).to eq([ nil, nil ])

    allow(calls).to receive(:create).and_return(true)
    described_class.perform_now(first.id, 2)
    expect(first.reload.reports_rung_together).to eq([ second ])
  end

  it "gives up after a few tries" do
    allow(calls).to receive(:create).and_raise(Twilio::REST::TwilioError.new("connection dropped"))

    expect { described_class.perform_now(emergency.id, described_class::MAX_ATTEMPTS) }.not_to have_enqueued_job(described_class)
  end

  it "rings again when a job stopped halfway through is rerun, but not once it has finished" do
    report = emergency
    job = described_class.new(report.id)
    stopped = Class.new(Exception) # rubocop:disable Lint/InheritException
    attempts = 0
    allow(calls).to receive(:create) { (attempts += 1) == 2 ? raise(stopped) : true }

    expect { job.perform(report.id) }.to raise_error(stopped)
    job.perform(report.id)
    expect(attempts).to eq(4)

    job.perform(report.id)
    expect(attempts).to eq(4)
  end
end
