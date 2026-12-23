require "rails_helper"

# ApplicationMailer#hold_mail_for_paused_event: one switch, on an event or its
# series, that stops everything Attend emails for that event.
RSpec.describe "Pausing email for an event", type: :mailer do
  let(:series) { create(:event_series) }
  let(:event) { create(:event, name: "Quiet Camp", event_series: series) }
  let(:staff_user) { create(:user, email: "staffer@example.com") }
  let(:assignment) { event.event_role_assignments.create!(user: staff_user, role: "event_admin") }

  def send_staff_mail
    EventStaffMailer.added_to_event(assignment: assignment).deliver_now
  end

  it "sends as usual when nothing is paused" do
    expect { send_staff_mail }.to change { ActionMailer::Base.deliveries.size }.by(1)
  end

  it "drops the mail, and logs nothing, when the event has email paused" do
    event.update!(emails_paused: true)

    expect { send_staff_mail }
      .to not_change { ActionMailer::Base.deliveries.size }
      .and(not_change { EmailLog.count })
  end

  it "drops the mail when the event's series has email paused" do
    series.update!(emails_paused: true)

    expect(event.reload).to be_emails_paused
    expect { send_staff_mail }.not_to change { ActionMailer::Base.deliveries.size }
  end

  it "keeps sending mail that isn't for an event" do
    event.update!(emails_paused: true)

    expect {
      ApiTokenMailer.with(email: "owner@example.com", token_name: "CI", token_kind: "event", event_name: event.name)
        .revoked.deliver_now
    }.to change { ActionMailer::Base.deliveries.size }.by(1)
  end

  it "leaves a guardian looking uninvited, so the invite isn't counted as sent" do
    event.update!(emails_paused: true)
    gpe = create(:guardian_participant_event, :never_sent, participant_event: create(:participant_event, event: event))

    mail = GuardianMailer.invitation(guardian_participant_event: gpe)

    expect(mail.message).to be_a(ActionMailer::Base::NullMail)
    expect(gpe.reload.invite_token_sent_at).to be_nil
  end
end
