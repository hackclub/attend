require "rails_helper"

RSpec.describe ProcessImportBatchJob do
  # The CSV birthdays are fixed, so the event used to check age must be too.
  let(:event) { create(:event, starts_at: Time.utc(2025, 12, 19, 17), ends_at: Time.utc(2025, 12, 21, 21)) }

  it "scrubs imported CSV rows after the batch completes" do
    import_batch = ImportBatch.create!(
      event: event,
      status: :pending,
      total_count: 1,
      send_invitations: false,
      rows_data: [
        {
          email: "participant@example.com",
          legal_first_name: "Pat",
          legal_last_name: "Example",
          phone: "+14155550123",
          date_of_birth: "1/15/08",
          address_line_1: "123 Main St"
        }
      ]
    )

    described_class.perform_now(import_batch.id)

    expect(import_batch.reload).to be_completed
    expect(import_batch.imported_count).to eq(1)
    expect(import_batch.rows_data).to eq([])
  end

  it "enqueues every invitation without pausing between them" do
    rows = %w[first second third].map do |label|
      { email: "#{label}-invitee@example.com", legal_first_name: "Pat", legal_last_name: label.capitalize }
    end
    import_batch = ImportBatch.create!(event: event, status: :pending, total_count: rows.size,
      send_invitations: true, rows_data: rows)
    job = described_class.new
    allow(job).to receive(:sleep)

    expect { job.perform(import_batch.id) }
      .to have_enqueued_mail(ParticipantMailer, :invitation).exactly(3).times

    expect(job).not_to have_received(:sleep)
    expect(import_batch.reload).to have_attributes(status: "completed", invites_sent_count: 3)
  end

  it "imports a row whose parent email repeats the participant's, without a guardian" do
    import_batch = ImportBatch.create!(
      event: event,
      status: :pending,
      total_count: 1,
      send_invitations: false,
      rows_data: [
        {
          email: "solo@example.com",
          legal_first_name: "Pat",
          legal_last_name: "Example",
          parent_first_name: "Pat",
          parent_last_name: "Example",
          parent_email: "SOLO@example.com"
        }
      ]
    )

    expect { described_class.perform_now(import_batch.id) }.not_to change(Guardian, :count)

    import_batch.reload
    expect(import_batch.imported_count).to eq(1)
    expect(import_batch.errors_data.map { |e| e["error"] })
      .to include(a_string_matching(/Parent email is the same as the participant's email/))
  end

  describe "a row for someone Attend already knows" do
    let!(:known) do
      create(:participant, email: "known@example.com", user: create(:user, email: "known@example.com"),
        legal_first_name: "Robin", legal_last_name: "Vale", date_of_birth: Date.new(2011, 6, 1), phone: "+12025550147",
        address_line_1: "742 Evergreen Terrace")
    end

    before { create(:participant_event, participant: known, event: create(:event), status: :complete) }

    def import(row)
      ImportBatch.create!(event: event, status: :pending, total_count: 1, send_invitations: false,
        rows_data: [ { email: "Known@example.com" }.merge(row) ]).tap { |batch| described_class.perform_now(batch.id) }.reload
    end

    it "puts only what the file says on this event, and changes nothing the person gave others" do
      expect {
        import(legal_first_name: "Rob", legal_last_name: "Vail", date_of_birth: "2008-02-03", phone: "+12025550199")
      }.not_to change { known.reload.attributes }

      expect(event.participants.sole).to have_attributes(
        email: "known@example.com", user_id: nil, legal_first_name: "Rob", legal_last_name: "Vail",
        date_of_birth: Date.new(2008, 2, 3), phone: "+12025550199", address_line_1: nil
      )
    end

    it "gives the same answer as for anyone else when names are missing or the birthday on file is too old" do
      expect(import({}).errors_data.sole["error"]).to include("Legal first name can't be blank")

      known.update!(date_of_birth: 30.years.ago.to_date)
      expect(import(legal_first_name: "Rob", legal_last_name: "Vail").imported_count).to eq(1)
    end

    it "still refuses someone banned by the Slack ID on their own record" do
      known.update!(slack_user_id: "U0TESTBAN1")
      ban = build(:ban, email: "someone.else@example.com")
      ban.ban_slack_ids.build(slack_id: "U0TESTBAN1")
      ban.save!

      expect(import(legal_first_name: "Rob", legal_last_name: "Vail").errors_data.sole["error"]).to include("banned from events")
      expect(event.participants).to be_empty
    end
  end

  describe "the Groups column" do
    def import_with_groups(groups)
      import_batch = ImportBatch.create!(
        event: event, status: :pending, total_count: 1, send_invitations: false,
        rows_data: [ { email: "grouped@example.com", legal_first_name: "Pat", legal_last_name: "Example", groups: groups } ]
      )
      described_class.perform_now(import_batch.id)
      ParticipantEvent.find_by!(event: event, participant: Participant.find_by!(email: "grouped@example.com"))
    end

    it "matches existing groups by name or slug, adds new ones last, and skips a name that can't be a group" do
      event.update!(groups_enabled: true)
      red = event.groups.create!(name: "Red Team", position: 3)

      participant_event = import_with_groups("red-team; Red\u00A0 team!, Green Team, !!!")

      green = event.groups.find_by!(name: "Green Team")
      expect(participant_event.groups).to contain_exactly(red, green)
      expect(green.position).to eq(4)
      expect(ImportBatch.last.errors_data.pluck("error")).to include(a_string_starting_with('Group "!!!" not added'))
    end
  end
end
