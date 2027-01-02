require "rails_helper"

RSpec.describe Guardians::Update do
  let(:event) { create(:event) }
  let(:participant) { create(:participant, date_of_birth: 15.years.ago.to_date) }
  let(:participant_event) { create(:participant_event, event: event, participant: participant, status: :awaiting_guardian) }
  let(:guardian) { create(:guardian, :with_address, email: "parent@example.con") }
  let!(:link) { create(:guardian_participant_event, participant_event: participant_event, guardian: guardian) }
  let(:global_admin) { create(:user, global_role: "global_admin") }

  def staff(role)
    create(:user).tap { |user| EventRoleAssignment.create!(user: user, event: event, role: role) }
  end

  def context_for(user, surface:)
    Operation::Context.new(surface: surface, user: user, event: event)
  end

  def update(context, attributes, reference: link, **options)
    described_class.call(context, participant_event: participant_event, guardian_participant_event: reference,
      attributes: attributes, **options)
  end

  around { |example| Current.set(event: event) { example.run } }

  it "corrects the email, kills the link sent to the old address, and audits it redacted" do
    old_token = link.generate_invite_token!
    link.update!(invite_token_sent_at: 1.day.ago)

    result = update(context_for(global_admin, surface: :html), { email: "parent@example.com", city: "Shelbyville" })

    expect(result).to be_success
    expect(guardian.reload).to have_attributes(email: "parent@example.com", city: "Shelbyville")
    expect { GuardianParticipantEvent.find_by_invite_token!(old_token) }.to raise_error(ActiveRecord::RecordNotFound)

    log = AuditLog.sole
    expect(log.action).to eq("record_update")
    expect(log.record).to eq(guardian)
    expect(log.changed_fields).to eq("email" => "[REDACTED]", "city" => "[REDACTED]")
    expect(log.metadata).to include("invite_revoked" => true, "guardian_participant_event_id" => link.id)
    expect(log.to_json).not_to include("parent@example", "Shelbyville", "Springfield")
  end

  %i[html mcp].each do |surface|
    it "revokes both siblings' old links when the shared email is corrected through #{surface}" do
      sibling = create(:guardian_participant_event, guardian: guardian,
        participant_event: create(:participant_event, event: event))
      unrelated = create(:guardian_participant_event, participant_event: create(:participant_event, event: event))
      unrelated_token = unrelated.generate_invite_token!
      old_tokens = [ link, sibling ].map do |affected_link|
        affected_link.update!(invite_last_used_at: 1.hour.ago)
        affected_link.generate_invite_token!
      end
      old_tokens.each { |token| expect(GuardianParticipantEvent.find_by_invite_token!(token)).to be_present }

      result = update(context_for(staff("event_admin"), surface: surface), { email: "parent@example.com" })

      expect(result).to be_success
      [ link, sibling ].each_with_index do |affected_link, index|
        expect(affected_link.reload).to have_attributes(
          invite_token_ciphertext: nil, invite_token_digest: nil, invite_token_issued_at: nil,
          invite_token_sent_at: nil, invite_last_used_at: nil
        )
        expect { GuardianParticipantEvent.find_by_invite_token!(old_tokens[index]) }
          .to raise_error(ActiveRecord::RecordNotFound)
        new_token = affected_link.renew_invite_token!
        expect(new_token).not_to eq(old_tokens[index])
        expect(GuardianParticipantEvent.find_by_invite_token!(new_token)).to eq(affected_link)
        expect { GuardianParticipantEvent.find_by_invite_token!(old_tokens[index]) }
          .to raise_error(ActiveRecord::RecordNotFound)
      end
      expect(GuardianParticipantEvent.find_by_invite_token!(unrelated_token)).to eq(unrelated)
    end
  end

  it "revokes pending links at other events even when the selected link is completed" do
    link.update!(status: :completed, completed_at: Time.current)
    completed_token = link.generate_invite_token!
    sibling = create(:guardian_participant_event, guardian: guardian, status: :in_progress)
    sibling_token = sibling.generate_invite_token!

    result = update(context_for(global_admin, surface: :html), { email: "parent@example.com" })

    expect(result).to be_success
    expect { GuardianParticipantEvent.find_by_invite_token!(sibling_token) }.to raise_error(ActiveRecord::RecordNotFound)
    expect(GuardianParticipantEvent.find_by_invite_token!(completed_token)).to eq(link)
    expect(AuditLog.sole.metadata).to include("invite_revoked" => true)
  end

  it "preserves siblings' links when the normalized email does not change" do
    sibling = create(:guardian_participant_event, guardian: guardian,
      participant_event: create(:participant_event, event: event))
    token = sibling.generate_invite_token!

    result = update(context_for(global_admin, surface: :html), { email: " PARENT@EXAMPLE.CON ", city: "Shelbyville" })

    expect(result).to be_success
    expect(GuardianParticipantEvent.find_by_invite_token!(token)).to eq(sibling)
  end

  it "tells the old address when staff change the email or phone, and only then" do
    admin = context_for(staff("event_admin"), surface: :html)
    notice = [ GuardianMailer, :contact_details_changed ]

    expect { update(admin, { email: "new@example.com", phone: "+12025550188" }, require_policy: false) }
      .to have_enqueued_mail(*notice).once
      .with(guardian_participant_event: link, email: "parent@example.con", changed: %w[email phone], by_staff: true)
    expect { update(admin, { email: "new@example.com", city: "Shelbyville" }, require_policy: false) }.not_to have_enqueued_mail(*notice)
    expect { update(admin, { email: participant.email }, require_policy: false) }.not_to have_enqueued_mail(*notice)

    guardian.reload.update!(phone: nil)
    expect { update(admin, { phone: "+12025550188" }, require_policy: false) }.not_to have_enqueued_mail(*notice)
  end

  it "says in that email that the event's staff made the change, without the new details" do
    mail = GuardianMailer.contact_details_changed(guardian_participant_event: link, email: "old@example.com",
      changed: %w[email], by_staff: true)

    expect(mail.to).to eq([ "old@example.com" ])
    [ mail.text_part, mail.html_part ].each do |part|
      expect(CGI.unescapeHTML(part.body.decoded)).to include("changed by the event's staff", "If you asked for that")
      expect(part.body.decoded).not_to include("portal link", guardian.email)
    end
  end

  it "leaves the link alone when the email didn't change or the guardian has finished" do
    token = link.generate_invite_token!

    update(context_for(global_admin, surface: :html), { legal_first_name: "Janet" })
    expect(GuardianParticipantEvent.find_by_invite_token!(token)).to eq(link)

    link.update!(status: :completed, completed_at: Time.current)
    update(context_for(global_admin, surface: :html), { email: "parent@example.com" })
    expect(link.reload.invite_token_digest).to be_present
  end

  it "refuses a guardian another event's registration links to, except for an admin of both events" do
    other_event = create(:guardian_participant_event, guardian: guardian).participant_event.event
    admin = staff("event_admin")

    %i[html mcp].each do |surface|
      result = update(context_for(admin, surface: surface), { email: "changed@example.com" })
      expect(result.code).to eq(:linked_to_other_event)
    end
    EventRoleAssignment.create!(user: admin, event: other_event, role: "ops")
    expect(update(context_for(admin, surface: :html), { email: "changed@example.com" }).code).to eq(:linked_to_other_event)
    expect(guardian.reload.email).to eq("parent@example.con")

    EventRoleAssignment.create!(user: admin, event: other_event, role: "event_admin")
    expect(update(context_for(admin, surface: :mcp), { email: "changed@example.com" })).to be_success
    expect(update(context_for(global_admin, surface: :html), { email: "other@example.com" })).to be_success
  end

  it "still lets event staff correct a guardian shared by siblings at their own event" do
    create(:guardian_participant_event, guardian: guardian, participant_event: create(:participant_event, event: event))

    expect(update(context_for(staff("event_admin"), surface: :html), { email: "parent@example.com" })).to be_success
  end

  it "accepts the link's id, looked up inside the registration" do
    other_link = create(:guardian_participant_event, participant_event: create(:participant_event, event: event))

    expect(update(context_for(global_admin, surface: :mcp), { legal_first_name: "Janet" }, reference: link.id)).to be_success
    expect { update(context_for(global_admin, surface: :mcp), { legal_first_name: "Janet" }, reference: other_link.id) }
      .to raise_error(ActiveRecord::RecordNotFound)
  end

  it "refuses a phone that is also the participant's" do
    participant.update!(phone: "+12025550123")

    result = update(context_for(global_admin, surface: :html), { phone: "+1 202 555 0123" })

    expect(result.code).to eq(:phone_matches_participant)
    expect(result.record.errors[:phone]).to be_present
    expect(guardian.reload.phone).to eq("+12025559876")
  end

  it "comes back invalid when the guardian can't be saved" do
    result = update(context_for(global_admin, surface: :html), { email: participant.email })

    expect(result.code).to eq(:invalid)
    expect(result.record).to eq(guardian)
    expect(AuditLog.count).to eq(0)
  end

  it "undoes the correction and all revocations if any shared link cannot be revoked" do
    token = link.generate_invite_token!
    sibling = create(:guardian_participant_event, guardian: guardian,
      participant_event: create(:participant_event, event: event))
    sibling_token = sibling.generate_invite_token!
    revocations = 0
    allow_any_instance_of(GuardianParticipantEvent).to receive(:revoke_invite_token!).and_wrap_original do |method|
      revocations += 1
      raise ActiveRecord::RecordInvalid.new(method.receiver) if revocations == 2

      method.call
    end

    expect do
      result = update(context_for(global_admin, surface: :html), { email: "parent@example.com" })
      expect(result.code).to eq(:invalid)
    end.not_to have_enqueued_mail(GuardianMailer, :contact_details_changed)

    expect(revocations).to eq(2)
    expect(guardian.reload.email).to eq("parent@example.con")
    expect(GuardianParticipantEvent.find_by_invite_token!(token)).to eq(link)
    expect(GuardianParticipantEvent.find_by_invite_token!(sibling_token)).to eq(sibling)
    expect(AuditLog.count).to eq(0)
  end

  # The admin UI allows non-login corrections without manage_guardians?.
  # Login contacts always require it, including when that waiver is supplied.
  describe "who may" do
    it "holds ops to manage_guardians? unless the caller waives the policy check" do
      ops = staff("ops")

      expect(update(context_for(ops, surface: :html), { legal_first_name: "Janet" }, require_policy: false)).to be_success
      %i[html api mcp].each do |surface|
        expect { update(context_for(ops, surface: surface), { legal_first_name: "Janice" }) }
          .to raise_error(Pundit::NotAuthorizedError)
      end
      expect(guardian.reload.legal_first_name).to eq("Janet")
    end

    it "never waives guardian management for changed login contacts" do
      ops = staff("ops")
      token = link.generate_invite_token!
      before = guardian.attributes

      %i[html api mcp].each do |surface|
        [ { email: ops.email }, { phone: "+12025550188" }, { email: ops.email, city: "Shelbyville" } ].each do |attributes|
          expect { update(context_for(ops, surface: surface), attributes, require_policy: false) }
            .to raise_error(Pundit::NotAuthorizedError)
          expect(guardian.reload.attributes).to eq(before)
          expect(GuardianParticipantEvent.find_by_invite_token!(token)).to eq(link)
        end
      end
      expect(AuditLog.count).to eq(0)
    end

    it "allows unchanged normalized login contacts alongside non-login corrections" do
      ops = context_for(staff("ops"), surface: :html)

      result = update(ops, { email: " PARENT@EXAMPLE.CON ", phone: "+1 202 555 9876", city: "Shelbyville" }, require_policy: false)

      expect(result).to be_success
      expect(guardian.reload).to have_attributes(email: "parent@example.con", phone: "+12025559876", city: "Shelbyville")
    end

    it "lets an event admin through either way" do
      admin = staff("event_admin")

      expect(update(context_for(admin, surface: :html), { legal_first_name: "Janet" }, require_policy: false)).to be_success
      expect(update(context_for(admin, surface: :mcp), { legal_first_name: "Janice" })).to be_success
    end

    it "refuses a role that can't see PII on this event even with the policy check waived" do
      result = update(context_for(staff("limited"), surface: :html), { legal_first_name: "Janet" }, require_policy: false)

      expect(result.code).to eq(:pii_restricted)
      expect(guardian.reload.legal_first_name).to eq("Jane")
    end
  end
end
