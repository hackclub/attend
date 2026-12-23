require "rails_helper"

RSpec.describe "Automated texts that aren't for support staff" do
  let(:phone) { "+14155550111" }
  let!(:ticket) { Ticket.create!(channel: "sms", phone_number: phone, status: "open") }
  let(:report) do
    IncidentReport.create!(event: create(:event), reporter_name: "Robin Example", reporter_email: "robin@example.com", reporter_phone: phone,
                           reporter_role: "participant", incident_type: "other", priority: "s2",
                           summary: "Fictional report", details: "Fictional details")
  end

  before do
    allow(Setting).to receive(:twilio_enabled?).and_return(true)
    allow_any_instance_of(TwilioService).to receive(:configured?).and_return(true)
    allow_any_instance_of(TwilioService).to receive(:create_message) { { "sid" => "SM#{SecureRandom.hex(4)}", "status" => "queued" } }
    allow(SmsRoute).to receive(:sender_for).and_return("+15075550100")
  end

  it "sends the report confirmation without adding it to the reporter's ticket" do
    expect { SendIncidentReportConfirmationSmsJob.perform_now(report.id) }.to change(AutomatedSmsLog, :count).by(1)

    expect(ticket.ticket_messages).to be_empty
  end

  it "sends HQ's update without adding it to the reporter's ticket" do
    comment = IncidentReportComment.create!(incident_report: report, user: create(:user), body: "We are looking into it")

    expect { SendIncidentReportUpdateSmsJob.perform_now(comment.id) }.to change(AutomatedSmsLog, :count).by(1)

    expect(ticket.ticket_messages).to be_empty
  end

  it "sends a staff alert without adding it to that staff member's own ticket" do
    Setting.support_sms_notifications_enabled = true
    Setting.support_sms_notification_numbers = [ phone ]
    other = Ticket.create!(channel: "sms", phone_number: "+14155550122", status: "open")
    message = TicketMessage.create!(ticket: other, direction: "inbound", channel: "sms", body: "Private question")

    expect { SendSupportTicketSmsNotificationJob.perform_now(message.id, "new_ticket") }.to change(AutomatedSmsLog, :count).by(1)

    expect(ticket.ticket_messages).to be_empty
  end
end
