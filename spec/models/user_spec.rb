require "rails_helper"

RSpec.describe User, type: :model do
  describe "encryption of Hack Club Auth PII" do
    let(:claims) do
      {
        "given_name" => "Sofia",
        "phone_number" => "+18025550143",
        "birthdate" => "2008-04-02",
        "address" => { "locality" => "Shelburne", "region" => "VT" }
      }
    end

    def raw_column(user, column)
      User.connection.select_value(
        User.sanitize_sql_array([ "SELECT #{column}::text FROM users WHERE id = ?", user.id ])
      )
    end

    it "stores oidc_claims as ciphertext but reads back the hash" do
      user = create(:user, oidc_claims: claims)

      raw = raw_column(user, :oidc_claims)
      expect(raw).not_to include("8025550143", "Shelburne", "2008-04-02")
      expect(raw).to include("\"p\":", "\"iv\":")
      expect(user.reload.oidc_claims).to eq(claims)
    end

    it "stores phone_number as ciphertext but reads back the number" do
      user = create(:user, phone_number: "+18025550143")

      expect(raw_column(user, :phone_number)).not_to include("8025550143")
      expect(user.reload.phone_number).to eq("+18025550143")
    end

    it "still reads legacy plaintext rows written before the backfill" do
      user = create(:user)
      user.update_columns(oidc_claims: claims, phone_number: "+18025550143")

      user.reload
      expect(user.oidc_claims).to eq(claims)
      expect(user.phone_number).to eq("+18025550143")
    end

    it "re-encrypts legacy rows the way encrypt_pii:backfill does" do
      user = create(:user)
      user.update_columns(oidc_claims: claims, phone_number: "+18025550143")
      user.reload

      # Mirrors lib/tasks/encrypt_pii_backfill.rake: mark dirty, save past validations.
      %i[oidc_claims phone_number].each { |attr| user.public_send("#{attr}_will_change!") }
      expect(user.save(validate: false)).to be(true)

      expect(raw_column(user, :oidc_claims)).not_to include("8025550143", "Shelburne")
      expect(raw_column(user, :phone_number)).not_to include("8025550143")
      expect(user.reload.oidc_claims).to eq(claims)
      expect(user.phone_number).to eq("+18025550143")
    end

    describe "#backfill_contact_from_claims!" do
      it "encrypts the phone number it copies out of the claims" do
        user = create(:user, oidc_claims: { "phone_number" => "+18025550143", "slack_id" => "U123ABC" })

        user.backfill_contact_from_claims!

        expect(user.reload.phone_number).to eq("+18025550143")
        expect(user.slack_user_id).to eq("U123ABC")
        expect(raw_column(user, :phone_number)).not_to include("8025550143")
      end

      it "does not clobber values the user set manually" do
        user = create(:user, phone_number: "+18025550100", slack_user_id: "UMANUAL",
                             oidc_claims: { "phone_number" => "+18025550143", "slack_id" => "U123ABC" })

        user.backfill_contact_from_claims!

        expect(user.reload.phone_number).to eq("+18025550100")
        expect(user.slack_user_id).to eq("UMANUAL")
      end

      it "is not blocked by a record that fails validation" do
        user = create(:user, oidc_claims: { "phone_number" => "+18025550143" })
        user.update_column(:email, "")

        expect { user.backfill_contact_from_claims! }.not_to raise_error
        expect(user.reload.phone_number).to eq("+18025550143")
      end
    end
  end

  describe "#sync_slack_id_to_participant" do
    let(:user) { create(:user, oidc_claims: { "slack_id" => "U123ABC" }) }
    let!(:participant) { create(:participant, user: user) }

    it "copies the slack_id from oidc_claims to the participant" do
      user.sync_slack_id_to_participant
      expect(participant.reload.slack_user_id).to eq("U123ABC")
    end

    it "does not raise when the participant has otherwise-invalid data" do
      # Legacy records can hold a phone that fails the current validation;
      # syncing the Slack ID at sign-in must not be blocked by that.
      participant.update_column(:phone, "not-a-phone")

      expect { user.sync_slack_id_to_participant }.not_to raise_error
      expect(participant.reload.slack_user_id).to eq("U123ABC")
    end

    it "does nothing when there is no slack_id claim" do
      user.update!(oidc_claims: {})
      user.sync_slack_id_to_participant
      expect(participant.reload.slack_user_id).to be_nil
    end

    it "syncs the row it is given when the account is linked to more than one" do
      duplicate = create(:participant)
      duplicate.update_columns(user_id: user.id)

      expect(user.pending_participant_slack_id(duplicate)).to eq("U123ABC")
      user.sync_slack_id_to_participant(duplicate)

      expect(duplicate.reload.slack_user_id).to eq("U123ABC")
    end

    it "leaves a participant that belongs to someone else alone" do
      stranger = create(:participant, user: create(:user))

      expect(user.pending_participant_slack_id(stranger)).to be_nil
      user.sync_slack_id_to_participant(stranger)

      expect(stranger.reload.slack_user_id).to be_nil
    end
  end

  describe "#verified_slack_id" do
    it "keeps a plain, upcased copy of the Hack Club Auth Slack ID in step with the claims" do
      user = create(:user, oidc_claims: { "slack_id" => " u123abc " })
      expect(user.reload.verified_slack_id).to eq("U123ABC")

      user.update!(oidc_claims: { "slack_id" => "U1,U2" })
      expect(user.reload.verified_slack_id).to be_nil
    end

    it "ignores the profile override" do
      user = create(:user, slack_user_id: "U999XYZ")
      expect(user.verified_slack_id).to be_nil
    end

    it "heals a stale copy on the next save even though the claims are unchanged" do
      user = create(:user, oidc_claims: { "slack_id" => "U0FAKE111" })
      # A write that skipped the callback (old code mid-deploy, a missed backfill)
      user.update_column(:verified_slack_id, nil)

      user.update!(name: "Testy McTestface")
      expect(user.reload.verified_slack_id).to eq("U0FAKE111")

      user.update_column(:verified_slack_id, "U0WRONG99")
      user.save!
      expect(user.reload.verified_slack_id).to eq("U0FAKE111")
    end

    it "does not write the column when the copy already matches" do
      user = create(:user, oidc_claims: { "slack_id" => "U0FAKE111" })
      user.reload

      user.name = "Testy McTestface"
      expect(user).to receive(:verified_slack_id=).never
      user.save!
      expect(user.saved_changes).not_to have_key("verified_slack_id")
    end
  end

  describe "#sync_email_to_participant" do
    let(:user) { create(:user, email: "new@example.com") }
    let!(:participant) { create(:participant, user: user, email: "old@example.com") }

    it "copies the user's email to the participant" do
      user.sync_email_to_participant
      expect(participant.reload.email).to eq("new@example.com")
    end

    it "does not raise when the participant has otherwise-invalid data" do
      participant.update_column(:phone, "not-a-phone")

      expect { user.sync_email_to_participant }.not_to raise_error
      expect(participant.reload.email).to eq("new@example.com")
    end

    # The release job would otherwise mail the address the person just left.
    it "moves the participant's held invitation to the new address" do
      user.previous_email_at_sign_in = "old@example.com"
      invitation = create(:invitation, email: "old@example.com", sent_at: nil)
      create(:participant_event, event: invitation.event, participant: participant, status: :invited)

      user.sync_email_to_participant

      expect(invitation.reload.email).to eq("new@example.com")
    end

    it "does nothing when there is no linked participant" do
      participant.destroy!
      expect { user.reload.sync_email_to_participant }.not_to raise_error
    end
  end

  describe ".from_omniauth" do
    # Mirrors what OmniAuth::Strategies::HackClub#info builds, so this covers
    # the model half of the flow (see spec/lib/omniauth/strategies for the rest).
    def auth_hash(raw_info, scope = nil)
      identity = raw_info["identity"] || {}
      email = raw_info["email"] || identity["primary_email"]
      first_name = raw_info["given_name"] || identity["first_name"]
      last_name = raw_info["family_name"] || identity["last_name"]
      OmniAuth::AuthHash.new(
        provider: "hack_club",
        uid: identity["id"],
        info: {
          email: email,
          first_name: first_name,
          last_name: last_name,
          name: raw_info["name"] ||
            [ first_name, last_name ].compact.join(" ").presence ||
            email&.split("@")&.first
        },
        extra: { raw_info: raw_info, scope: scope }.compact
      )
    end

    let(:identity) do
      {
        "id" => "ident!ABC123",
        "primary_email" => "sofiacegan@gmail.com",
        "slack_id" => "U07BLJ1MBEE",
        "verification_status" => "verified"
      }
    end

    it "keeps the directory groups from userinfo, and drops them once they're gone" do
      user = User.from_omniauth(auth_hash("identity" => identity, "groups" => [ User::SELF_SERVE_EVENTS_GROUP ]))
      expect(user.hca_groups).to eq([ User::SELF_SERVE_EVENTS_GROUP ])
      expect(user).to be_self_serve_event_creator
      expect(user).to be_admin

      user = User.from_omniauth(auth_hash("identity" => identity, "groups" => []))
      expect(user).not_to be_self_serve_event_creator

      user = User.from_omniauth(auth_hash("identity" => identity))
      expect(user.hca_groups).to eq([])
      expect(user).not_to be_admin
    end

    it "uses the OIDC name claims rather than the email local part" do
      user = User.from_omniauth(auth_hash(
        "identity" => identity,
        "name" => "Sofia Cegan",
        "given_name" => "Sofia",
        "family_name" => "Cegan",
        "birthdate" => "2008-04-02",
        "address" => { "street_address" => "15 Falls Rd", "locality" => "Shelburne", "region" => "VT", "postal_code" => "05482", "country" => "US" }
      ))

      expect(user.name).to eq("Sofia Cegan")
      expect(user.oidc_claims).to include(
        "given_name" => "Sofia",
        "family_name" => "Cegan",
        "preferred_name" => "Sofia",
        "birthdate" => "2008-04-02",
        "slack_id" => "U07BLJ1MBEE"
      )
      # OIDC's address, in the shape of Hack Club Auth's own.
      expect(user.oidc_claims["addresses"]).to eq([
        { "line_1" => "15 Falls Rd", "city" => "Shelburne", "state" => "VT", "postal_code" => "05482", "country" => "US" }
      ])
      expect(user.oidc_claims).not_to have_key("address")
    end

    it "keeps every mailing address on the account, and nothing else about the address" do
      user = User.from_omniauth(auth_hash("identity" => identity.merge("addresses" => [
        { "id" => "addr!a", "first_name" => "Ada", "line_1" => "3 Example Lane", "city" => "Sample Town", "country" => "GB" },
        { "id" => "addr!b", "line_1" => "2 Sample Road", "city" => "Example City", "country" => "GB", "phone_number" => "+12025550123", "primary" => true }
      ])))

      expect(user.oidc_claims["addresses"]).to eq([
        { "id" => "addr!a", "line_1" => "3 Example Lane", "city" => "Sample Town", "country" => "GB" },
        { "id" => "addr!b", "line_1" => "2 Sample Road", "city" => "Example City", "country" => "GB", "primary" => true }
      ])
      expect(user.oidc_claims).not_to have_key("address")
      expect(user.hack_club_auth_addresses.first).to include("id" => "addr!b")
    end

    describe "addresses and legal names, which only the visa letter pages ask for" do
      let(:usual_scope) { "openid profile email slack_id phone birthdate verification_status groups" }
      let(:visa_scope) { "#{usual_scope} address legal_name" }
      let(:home) { { "id" => "addr!home", "line_1" => "2 Sample Road", "city" => "Example City", "country" => "GB", "primary" => true } }
      let(:visa_identity) { identity.merge("legal_first_name" => "Ada", "legal_last_name" => "Example", "addresses" => [ home ]) }

      it "keeps them through a later sign-in that wasn't granted them" do
        User.from_omniauth(auth_hash({ "identity" => visa_identity }, visa_scope))
        user = User.from_omniauth(auth_hash({ "identity" => identity.merge("slack_id" => "U0EXAMPLE2") }, usual_scope))

        expect(user.oidc_claims).to include("legal_first_name" => "Ada", "legal_last_name" => "Example", "addresses" => [ home ],
          "slack_id" => "U0EXAMPLE2")
      end

      # HCA leaves out an empty list of addresses, so a sign-in that was
      # granted them and got none means there are none.
      it "drops what's gone from the account when a sign-in was granted them" do
        User.from_omniauth(auth_hash({ "identity" => visa_identity }, visa_scope))
        user = User.from_omniauth(auth_hash({ "identity" => identity }, visa_scope))

        expect(user.oidc_claims.keys).not_to include("addresses", "address", "legal_first_name", "legal_last_name")
      end

      it "keeps only what goes with the scopes a sign-in wasn't granted" do
        User.from_omniauth(auth_hash({ "identity" => visa_identity }, visa_scope))
        user = User.from_omniauth(auth_hash({ "identity" => identity.merge("legal_first_name" => "Adaline", "legal_last_name" => "Example") },
          "#{usual_scope} legal_name"))

        expect(user.oidc_claims).to include("legal_first_name" => "Adaline", "addresses" => [ home ])
      end

      it "keeps the single address older sign-ins kept" do
        older = { "line_1" => "2 Sample Road", "city" => "Example City", "country" => "GB" }
        user = create(:user, email: identity["primary_email"], hack_club_account_id: identity["id"], oidc_claims: { "address" => older })

        User.from_omniauth(auth_hash({ "identity" => identity }, usual_scope))

        expect(user.reload.oidc_claims["address"]).to eq(older)
      end
    end

    it "repairs a stale verified_slack_id on sign-in when the claims haven't changed" do
      user = User.from_omniauth(auth_hash("identity" => identity))
      expect(user.verified_slack_id).to eq("U07BLJ1MBEE")
      user.update_column(:verified_slack_id, nil)

      User.from_omniauth(auth_hash("identity" => identity))

      expect(user.reload.verified_slack_id).to eq("U07BLJ1MBEE")
    end

    it "prefers the identity record's names when HCA returns both" do
      user = User.from_omniauth(auth_hash(
        "identity" => identity.merge("first_name" => "Sof", "last_name" => "Cegan"),
        "given_name" => "Sofia",
        "family_name" => "Cegan"
      ))

      expect(user.oidc_claims).to include("given_name" => "Sof", "preferred_name" => "Sof")
    end

    it "still creates the user when no name claims come back" do
      user = User.from_omniauth(auth_hash("identity" => identity))

      expect(user.name).to eq("sofiacegan")
      expect(user.oidc_claims).not_to have_key("given_name")
    end

    it "stores a normalized email on creation" do
      user = User.from_omniauth(auth_hash(
        "identity" => identity.merge("primary_email" => "  SofiaCegan@Gmail.COM ")
      ))

      expect(user.email).to eq("sofiacegan@gmail.com")
    end

    it "finds an existing user when HCA returns the email with different casing" do
      existing = create(:user, email: "sofiacegan@gmail.com")

      expect {
        found = User.from_omniauth(auth_hash(
          "identity" => identity.merge("primary_email" => "SofiaCegan@Gmail.com")
        ))
        expect(found.id).to eq(existing.id)
      }.not_to change(User, :count)

      expect(existing.reload.hack_club_account_id).to eq(identity["id"])
    end

    # An address passes to someone else when its owner moves their Hack Club
    # account to a new one and hasn't signed in to Attend since.
    it "refuses a Hack Club account whose email is on another Hack Club account's user" do
      existing = create(:user, email: identity["primary_email"], name: "Earlier Owner", hack_club_account_id: "ident!EARLIER")

      expect {
        User.from_omniauth(auth_hash("identity" => identity))
      }.to raise_error(User::HackClubAccountMismatch).and not_change(User, :count)

      expect(existing.reload).to have_attributes(hack_club_account_id: "ident!EARLIER", name: "Earlier Owner")
    end

    it "recovers when a concurrent request creates the user between lookup and insert" do
      winner = nil
      allow(User).to receive(:create!).and_wrap_original do |original, *args|
        # Simulate the racing request committing first: the row already
        # exists by the time this insert hits the unique index.
        winner = original.call(*args)
        raise ActiveRecord::RecordNotUnique, "duplicate key value violates unique constraint \"index_users_on_email\""
      end

      user = User.from_omniauth(auth_hash("identity" => identity))

      expect(user.id).to eq(winner.id)
      expect(user.email).to eq("sofiacegan@gmail.com")
    end

    it "re-raises when creation fails for reasons other than a duplicate" do
      expect {
        User.from_omniauth(auth_hash("identity" => identity.merge("primary_email" => nil)))
      }.to raise_error(ActiveRecord::RecordInvalid)
    end

    describe "when the HCA email changed" do
      let!(:account) do
        create(:user, email: "sofiaold@gmail.com", hack_club_account_id: identity["id"],
                      sign_in_count: 3)
      end

      it "updates the email and reports the previous one" do
        user = User.from_omniauth(auth_hash("identity" => identity))

        expect(user.id).to eq(account.id)
        expect(user.email).to eq("sofiacegan@gmail.com")
        expect(user.previous_email_at_sign_in).to eq("sofiaold@gmail.com")
      end

      it "carries the new email onto the linked participant" do
        participant = create(:participant, user: account, email: "sofiaold@gmail.com")

        User.from_omniauth(auth_hash("identity" => identity))

        expect(participant.reload.email).to eq("sofiacegan@gmail.com")
      end

      it "takes the participant's own invitations along to the new email" do
        participant = create(:participant, user: account, email: account.email)
        event = create(:participant_event, participant: participant).event
        invitation = create(:invitation, event: event, email: account.email)

        User.from_omniauth(auth_hash("identity" => identity))

        expect(invitation.reload.email).to eq(identity["primary_email"])
      end

      # An address the account never had was typed onto the record, and an
      # invitation sent there belongs to whoever really has it.
      it "leaves invitations sent to an address that was only typed onto the participant" do
        participant = create(:participant, user: account, email: "someone.else@example.com")
        event = create(:participant_event, participant: participant).event
        invitation = create(:invitation, event: event, email: "someone.else@example.com")

        User.from_omniauth(auth_hash("identity" => identity))

        expect(participant.reload.email).to eq(identity["primary_email"])
        expect(invitation.reload.email).to eq("someone.else@example.com")
      end

      context "when the new email belongs to a placeholder created by a staff invite" do
        let(:event) { create(:event) }
        let!(:placeholder) { create(:user, email: "sofiacegan@gmail.com") }
        let!(:invited_role) do
          EventRoleAssignment.create!(user: placeholder, event: event, role: "event_admin")
        end

        it "absorbs the placeholder: takes its email and role assignments" do
          user = User.from_omniauth(auth_hash("identity" => identity))

          expect(user.id).to eq(account.id)
          expect(user.email).to eq("sofiacegan@gmail.com")
          expect(user.previous_email_at_sign_in).to eq("sofiaold@gmail.com")
          expect(invited_role.reload.user_id).to eq(account.id)
          expect(user.event_admin_for?(event)).to be(true)
          expect(User.exists?(placeholder.id)).to be(false)
        end

        it "drops assignments the real account already has instead of duplicating" do
          EventRoleAssignment.create!(user: account, event: event, role: "event_admin")

          user = User.from_omniauth(auth_hash("identity" => identity))

          expect(user.email).to eq("sofiacegan@gmail.com")
          expect(EventRoleAssignment.where(event: event, role: "event_admin").pluck(:user_id))
            .to eq([ account.id ])
          expect(User.exists?(placeholder.id)).to be(false)
        end

        it "transfers series role assignments" do
          assignment = create(:series_role_assignment, user: placeholder)

          user = User.from_omniauth(auth_hash("identity" => identity))

          expect(assignment.reload.user_id).to eq(user.id)
        end

        it "promotes the global role granted to the placeholder" do
          placeholder.update!(global_role: :global_admin)

          user = User.from_omniauth(auth_hash("identity" => identity))

          expect(user.reload.global_admin?).to be(true)
        end

        it "does not demote the real account's global role" do
          account.update!(global_role: :global_admin)
          placeholder.update!(global_role: :read_only)

          user = User.from_omniauth(auth_hash("identity" => identity))

          expect(user.reload.global_admin?).to be(true)
        end
      end

      context "when the new email belongs to another active account" do
        let!(:other_account) do
          create(:user, email: "sofiacegan@gmail.com", hack_club_account_id: "ident!OTHER")
        end

        it "keeps the old email but still refreshes the claims" do
          user = User.from_omniauth(auth_hash("identity" => identity, "given_name" => "Sofia"))

          expect(user.id).to eq(account.id)
          expect(user.email).to eq("sofiaold@gmail.com")
          expect(user.previous_email_at_sign_in).to be_nil
          expect(user.oidc_claims).to include("given_name" => "Sofia")
          expect(other_account.reload.email).to eq("sofiacegan@gmail.com")
        end
      end

      context "when the placeholder has data that cannot be merged" do
        let!(:placeholder) { create(:user, email: "sofiacegan@gmail.com") }

        it "keeps the old email and does not break sign-in" do
          # A participant FK has no dependent rule, so the destroy raises and
          # the merge must roll back and degrade gracefully.
          create(:participant, user: placeholder)
          allow(Rails.logger).to receive(:error).and_call_original

          user = User.from_omniauth(auth_hash("identity" => identity))

          expect(user.id).to eq(account.id)
          expect(user.email).to eq("sofiaold@gmail.com")
          expect(User.exists?(placeholder.id)).to be(true)
        end
      end
    end
  end

  describe "#hack_club_auth_addresses" do
    let(:home) { { "id" => "addr!home", "line_1" => "2 Sample Road", "city" => "Example City", "country" => "GB", "primary" => true } }
    let(:school) { { "id" => "addr!school", "line_1" => "3 Example Lane", "city" => "Sample Town", "country" => "GB" } }

    it "lists the account's addresses with the primary one first" do
      expect(build(:user, oidc_claims: { "addresses" => [ school, home ] }).hack_club_auth_addresses).to eq([ home, school ])
      expect(build(:user, oidc_claims: { "addresses" => [ school.merge("primary" => false) ] }).hack_club_auth_addresses).to eq([ school.merge("primary" => false) ])
    end

    it "falls back to the one address a sign-in from before kept, in either shape" do
      oidc = { "street_address" => "15 Example Rd", "locality" => "Sample Town", "country" => "US" }

      expect(build(:user, oidc_claims: { "address" => home.except("id", "primary") }).hack_club_auth_addresses).to eq([ home.except("id", "primary") ])
      expect(build(:user, oidc_claims: { "address" => oidc }).hack_club_auth_addresses).to eq([ oidc ])
      expect(build(:user, oidc_claims: {}).hack_club_auth_addresses).to eq([])
    end

    it "goes by the list once a sign-in has one, even when it's empty" do
      expect(build(:user, oidc_claims: { "addresses" => [], "address" => home.except("id", "primary") }).hack_club_auth_addresses).to eq([])
    end
  end

  describe "#can_view_participant_pii?" do
    let(:event) { create(:event) }
    let(:user) { create(:user) }

    it "is false when the only role on the event is a PII-restricted one" do
      create(:event_role_assignment, user: user, event: event, role: "limited")

      expect(user.can_view_participant_pii?(event)).to be(false)
    end

    it "is false for read-only staff, on the event or everywhere" do
      create(:event_role_assignment, user: user, event: event, role: "read_only")

      expect(user.can_view_participant_pii?(event)).to be(false)
      expect(create(:user, global_role: "read_only").can_view_participant_pii?(event)).to be(false)
    end

    it "is true when the user also holds an unrestricted role on that event" do
      create(:event_role_assignment, user: user, event: event, role: "limited")
      create(:event_role_assignment, user: user, event: event, role: "ops")

      expect(user.can_view_participant_pii?(event)).to be(true)
    end

    it "is scoped per event" do
      other_event = create(:event)
      create(:event_role_assignment, user: user, event: event, role: "limited")
      create(:event_role_assignment, user: user, event: other_event, role: "ops")

      expect(user.can_view_participant_pii?(event)).to be(false)
      expect(user.can_view_participant_pii?(other_event)).to be(true)
    end

    it "falls back to any unrestricted role when no event is given" do
      create(:event_role_assignment, user: user, event: event, role: "limited")
      expect(user.can_view_participant_pii?).to be(false)

      create(:event_role_assignment, user: user, event: create(:event), role: "ops")
      expect(user.reload.can_view_participant_pii?).to be(true)
    end

    it "is true for global admins and series members" do
      expect(create(:user, global_role: "global_admin").can_view_participant_pii?(event)).to be(true)

      series_event = create(:event, event_series: create(:event_series))
      series_user = create(:user)
      SeriesRoleAssignment.create!(user: series_user, event_series: series_event.event_series, role: "organizer")
      create(:event_role_assignment, user: series_user, event: series_event, role: "limited")

      expect(series_user.can_view_participant_pii?(series_event)).to be(true)
    end

    it "fails closed for a user with no roles at all" do
      expect(user.can_view_participant_pii?(event)).to be(false)
    end
  end

  # Deleting a user used to raise ActiveRecord::InvalidForeignKey the moment
  # they had ever issued an API token. Each kind now survives its creator
  # differently, and the FK carries the matching ON DELETE so a raw SQL delete
  # behaves the same way as user.destroy.
  describe "destroying a user who issued API tokens" do
    let(:user) { create(:user, email: "departing@hackclub.com", global_role: "global_admin") }
    let(:event) { create(:event) }
    let(:series) { create(:event_series) }

    it "leaves an event API key working, with its creator nulled" do
      token = EventApiToken.generate_for(event, user: user, name: "integration")
      secret = token.token

      user.destroy!

      expect(token.reload.user_id).to be_nil
      expect(token.name).to eq("departing@integration")
      expect(EventApiToken.find_by_token(secret)).to eq(token)
    end

    it "leaves a series API key working, with its creator nulled" do
      token = SeriesApiToken.generate_for(series, user: user, name: "integration")
      secret = token.token

      user.destroy!

      expect(token.reload.user_id).to be_nil
      expect(SeriesApiToken.find_by_token(secret)).to eq(token)
    end

    # A global key's authority *is* its owner's global-admin standing, which
    # Api::V1::BaseController re-checks per request — so once they're gone the
    # key could never authenticate again, and its row cannot even be saved
    # (GlobalApiToken validates the owner is a global admin).
    it "takes the owner's global API tokens with them" do
      token = GlobalApiToken.generate_for(user, name: "superadmin")
      secret = token.token

      user.destroy!

      expect(GlobalApiToken).not_to exist(token.id)
      expect(GlobalApiToken.find_by_token(secret)).to be_nil
    end

    it "destroys a user holding all three kinds at once" do
      EventApiToken.generate_for(event, user: user, name: "e")
      SeriesApiToken.generate_for(series, user: user, name: "s")
      GlobalApiToken.generate_for(user, name: "g")

      expect { user.destroy! }.not_to raise_error
      expect(User).not_to exist(user.id)
    end

    # The FK is the backstop for anything that bypasses Active Record.
    it "applies the same rules to a raw SQL delete" do
      event_token = EventApiToken.generate_for(event, user: user, name: "e")
      series_token = SeriesApiToken.generate_for(series, user: user, name: "s")
      global_token = GlobalApiToken.generate_for(user, name: "g")

      User.connection.execute(
        User.sanitize_sql_array([ "DELETE FROM users WHERE id = ?", user.id ])
      )

      expect(event_token.reload.user_id).to be_nil
      expect(series_token.reload.user_id).to be_nil
      expect(GlobalApiToken).not_to exist(global_token.id)
    end
  end

  describe "#placeholder_account?" do
    it "is true for a user created by an admin invite" do
      expect(create(:user).placeholder_account?).to be(true)
    end

    it "is false once the account has a Hack Club account id" do
      expect(create(:user, hack_club_account_id: "ident!X").placeholder_account?).to be(false)
    end

    it "is false once the account has signed in" do
      expect(create(:user, sign_in_count: 1).placeholder_account?).to be(false)
    end
  end
end
