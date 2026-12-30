require "rails_helper"

RSpec.describe ParticipantEventPolicy do
  let(:event) { create(:event) }
  let(:participant_event) { create(:participant_event, event: event) }

  def staff(role, at: event)
    create(:user).tap { |user| create(:event_role_assignment, user: user, event: at, role: role) }
  end

  describe "#update_safeguarding?" do
    before { Current.event = event }
    after { Current.reset }

    %w[event_admin safeguarding_lead].each do |role|
      it "refuses #{role} staff on their own minor registration, but allows another participant's" do
        user = staff(role)
        own = create(:participant_event, event: event, participant: create(:participant, user: user))

        expect(described_class.new(user, own).update_safeguarding?).to be(false)
        expect(described_class.new(user, participant_event).update_safeguarding?).to be(true)
      end
    end

    it "also refuses series members on their own registration" do
      event.update!(event_series: create(:event_series))
      user = create(:series_role_assignment, event_series: event.event_series).user
      own = create(:participant_event, event: event, participant: create(:participant, user: user))

      expect(described_class.new(user, own).update_safeguarding?).to be(false)
      expect(described_class.new(user, participant_event).update_safeguarding?).to be(true)
    end

    it "refuses an unclaimed registration imported under a known address" do
      user = staff("event_admin")
      user.update!(oidc_claims: { "email" => "sam.imported@example.com" })
      imported = create(:participant, user: nil).tap { |participant| participant.update_column(:email, "Sam.Imported@Example.com") }
      own = create(:participant_event, event: event, participant: imported)

      expect(described_class.new(user, own).update_safeguarding?).to be(false)
    end

    it "preserves the global admin exemption on their own registration" do
      user = create(:user, global_role: "global_admin")
      own = create(:participant_event, event: event, participant: create(:participant, user: user))

      expect(described_class.new(user, own).update_safeguarding?).to be(true)
    end

    it "still refuses roles without safeguarding write access" do
      %w[ops limited read_only].each do |role|
        expect(described_class.new(staff(role), participant_event).update_safeguarding?).to be(false), role
      end
      expect(described_class.new(create(:user), participant_event).update_safeguarding?).to be(false)
    end

    it "still refuses access outside the current event" do
      user = staff("event_admin")
      Current.event = create(:event)

      expect(described_class.new(user, participant_event).update_safeguarding?).to be(false)
    end
  end

  describe "#guardian_portal_link?" do
    before { Current.event = event }
    after { Current.reset }

    it "is open to event admins and global admins only" do
      expect(described_class.new(staff("event_admin"), participant_event).guardian_portal_link?).to be(true)
      %w[ops limited safeguarding_lead read_only].each do |role|
        expect(described_class.new(staff(role), participant_event).guardian_portal_link?).to be(false), role
      end
      expect(described_class.new(create(:user, global_role: "global_admin"), participant_event).guardian_portal_link?).to be(true)
    end

    it "is closed to staff of another event" do
      outsider = staff("event_admin", at: create(:event))

      expect(described_class.new(outsider, participant_event).guardian_portal_link?).to be(false)
    end

    # show? lets a participant see their own registration. That must not
    # stretch to minting their guardian's portal link.
    it "is closed to the participant themself, who can still see their own record" do
      owner = create(:user)
      participant_event.participant.update_columns(user_id: owner.id)
      policy = described_class.new(owner.reload, participant_event)

      expect(policy.show?).to be(true)
      expect(policy.guardian_portal_link?).to be(false)
    end

    it "is closed to event admins on their own registration, and open to them on others" do
      user = staff("event_admin")
      own = create(:participant_event, event: event, participant: create(:participant, user: user))

      expect(described_class.new(user.reload, own).guardian_portal_link?).to be(false)
      expect(described_class.new(user, participant_event).guardian_portal_link?).to be(true)
    end

    # Imports and invitations make a record with no account on it, which stays
    # that way until the person opens onboarding.
    describe "a registration imported for the event admin's own address" do
      let(:user) { staff("event_admin") }

      def link_open_for?(email)
        # Written straight to the column, as rows from before emails were normalized.
        imported = create(:participant, user: nil).tap { |participant| participant.update_column(:email, email) }
        described_class.new(user, create(:participant_event, event: event, participant: imported)).guardian_portal_link?
      end

      it "is closed to them, whatever the case" do
        user.update!(email: "sam.staff@example.com")

        expect(link_open_for?("Sam.Staff@Example.com")).to be(false)
        expect(link_open_for?("someone.else@example.com")).to be(true)
      end

      it "is closed under any other address known to be theirs" do
        user.update!(person: Person.create!, oidc_claims: { "email" => "sam.claims@example.com" })
        user.person.email_addresses.create!(address: "sam.person@example.com", source: "user")
        create(:participant, user: user, email: "sam.registered@example.com")

        %w[sam.claims@example.com sam.person@example.com sam.registered@example.com].each do |email|
          expect(link_open_for?(email)).to be(false), email
        end
      end

      it "stays open for a record under their address that is someone else's account" do
        shared = create(:participant, user: create(:user)).tap { |participant| participant.update_column(:email, user.email) }

        expect(described_class.new(user, create(:participant_event, event: event, participant: shared)).guardian_portal_link?).to be(true)
      end
    end
  end
end
