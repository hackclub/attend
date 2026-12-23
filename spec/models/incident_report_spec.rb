require "rails_helper"

RSpec.describe IncidentReport, type: :model do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:event) { create(:event, starts_at: 1.day.ago, ends_at: 1.day.from_now) }
  let(:user) { create(:user) }

  def file(**attrs)
    create(:incident_report, event: event, **attrs)
  end

  describe "#dispatch_notifications!" do
    it "stops texting a number after a few reports naming it in a day" do
      3.times { file }
      report = file

      expect { report.dispatch_notifications! }
        .to have_enqueued_job(SendIncidentReportToSlackJob)
        .and have_enqueued_mail(IncidentReportMailer, :new_report)
        .and not_have_enqueued_job(SendIncidentReportConfirmationSmsJob)
    end

    it "texts the number again a day later" do
      travel_to(25.hours.ago) { 3.times { file } }

      expect { file.dispatch_notifications! }.to have_enqueued_job(SendIncidentReportConfirmationSmsJob)
    end

    it "stops texting for an account naming a different number each time" do
      5.times { |i| file(user: user, reporter_phone: "+1415555010#{i}") }
      report = file(user: user, reporter_phone: "+14155550109")
      someone_else = file(user: create(:user), reporter_phone: "+14155550110")

      expect { report.dispatch_notifications! }.not_to have_enqueued_job(SendIncidentReportConfirmationSmsJob)
      expect { someone_else.dispatch_notifications! }.to have_enqueued_job(SendIncidentReportConfirmationSmsJob)
    end

    it "stops ringing HQ for an account past its emergency reports in an hour, and says so on the report" do
      5.times { file(user: user, priority: "s0") }
      report = file(user: user, priority: "s0")

      expect { report.dispatch_notifications! }
        .to have_enqueued_job(SendIncidentReportToSlackJob)
        .and have_enqueued_mail(IncidentReportMailer, :new_report)
        .and not_have_enqueued_job(InitiateEmergencyIncidentCallsJob)
      expect(report.comments.last.body).to include("phones weren't rung")
    end

    it "still rings for someone whose phone number was named on other people's reports" do
      6.times { file(priority: "s0") }

      expect { file(user: user, priority: "s0").dispatch_notifications! }.to have_enqueued_job(InitiateEmergencyIncidentCallsJob)
    end
  end
end
