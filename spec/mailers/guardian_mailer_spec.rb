require "rails_helper"

RSpec.describe GuardianMailer, type: :mailer do
  describe "#waiver_signing" do
    let(:event) { create(:event, freedom_waivers_enabled: false, name: "Midnight") }
    let(:participant_event) do
      create(:participant_event, event: event, status: :awaiting_guardian,
        code_of_conduct_accepted_at: Time.current)
    end
    let(:guardian_participant_event) do
      create(:guardian_participant_event, participant_event: participant_event,
        status: :completed, completed_at: Time.current)
    end
    let!(:waiver) do
      create(:consent, participant_event: participant_event, status: :sent,
        participant_signed_at: Time.current, docuseal_guardian_slug: "guardian")
    end

    it "does not promise completion while another document remains" do
      document = create(:custom_document, event: event, name: "Hotel waiver")
      create(:consent, participant_event: participant_event, consent_type: :custom_document,
        custom_document: document, docuseal_participant_slug: "participant")

      mail = described_class.waiver_signing(
        guardian_participant_event: guardian_participant_event, consent: waiver
      )

      expect(mail.body.encoded).to include("remaining steps")
      expect(mail.body.encoded).not_to include("finalize everything")
      expect(mail.body.encoded).not_to include("registration will be complete")
    end

    it "says the final waiver will be processed when it is the only remaining task" do
      mail = described_class.waiver_signing(
        guardian_participant_event: guardian_participant_event, consent: waiver
      )

      expect(mail.body.encoded).to include("process the completed waiver")
    end

    it "names a custom document instead of calling it a waiver" do
      document = create(:custom_document, event: event, name: "Hotel consent")
      consent = create(:consent, participant_event: participant_event, consent_type: :custom_document,
        custom_document: document, status: :sent, participant_signed_at: Time.current,
        docuseal_guardian_slug: "guardian-doc")

      mail = described_class.waiver_signing(
        guardian_participant_event: guardian_participant_event, consent: consent
      )

      expect(mail.subject).to include(%(signed "Hotel consent"))
      expect(mail.body.encoded).to include("Hotel consent")
      expect(mail.body.encoded).to include("guardian-doc")
    end

    it "names the participant by legal name, not preferred name" do
      participant_event.participant.update!(legal_first_name: "Robin", preferred_name: "Birdie")

      mail = described_class.waiver_signing(
        guardian_participant_event: guardian_participant_event, consent: waiver
      )

      expect(mail.subject).to start_with("Robin signed their waiver")
      expect(mail.body.encoded).to include("Robin has completed their portion")
      expect(mail.body.encoded).not_to include("Birdie")
    end
  end

  # This one is copied to the participant.
  describe "#waiver_completion" do
    let(:participant_event) { create(:participant_event) }
    let(:guardian_participant_event) { create(:guardian_participant_event, participant_event: participant_event) }
    let!(:waiver) do
      create(:consent, :signed, participant_event: participant_event, docuseal_guardian_slug: "waiver-slug",
        guardian_signed_at: Time.current, document_url: "https://docs.example.com/waiver.pdf")
    end
    let(:mail) { described_class.waiver_completion(guardian_participant_event: guardian_participant_event) }
    let(:text) { mail.body.encoded }

    it "links the signed copies, not the guardian's signing pages" do
      create(:consent, :freedom_waiver, :signed, participant_event: participant_event, docuseal_guardian_slug: "freedom-slug",
        guardian_signed_at: Time.current, document_url: "https://docs.example.com/freedom.pdf")

      expect(mail.cc).to eq([ participant_event.participant.email ])
      expect(text).to include("https://docs.example.com/waiver.pdf", "https://docs.example.com/freedom.pdf")
      expect(text).not_to include("waiver-slug")
      expect(text).not_to include("freedom-slug")
    end

    it "leaves out a freedom waiver the guardian hasn't signed yet" do
      create(:consent, :freedom_waiver, participant_event: participant_event, status: :sent, docuseal_guardian_slug: "freedom-slug")

      expect(text).to include("https://docs.example.com/waiver.pdf")
      expect(text).not_to include("freedom-slug")
      expect(text).not_to include("View Freedom Waiver")
    end
  end

  describe "#optional_document_added" do
    let(:event) { create(:event, name: "Midnight") }
    let(:participant_event) { create(:participant_event, event: event) }
    let(:guardian_participant_event) do
      create(:guardian_participant_event, participant_event: participant_event,
        status: :completed, completed_at: Time.current)
    end

    before do
      participant_event.participant.update!(legal_first_name: "Robin")
      guardian_participant_event.guardian.update!(legal_first_name: "Pat", email: "pat@example.com")
    end

    it "links the guardian straight to the document their child added" do
      doc = create(:custom_document, :optional, :minors_only, event: event, name: "Zip Lining Waiver")

      mail = described_class.optional_document_added(
        guardian_participant_event: guardian_participant_event, custom_document: doc
      )

      expect(mail.to).to eq([ "pat@example.com" ])
      expect(mail.subject).to include("Robin signed up for an optional activity at Midnight")
      expect(mail.body.encoded).to include("Zip Lining Waiver")
      expect(mail.body.encoded).to include("documents/#{doc.id}")
      # The guardian must be told this is opt-in, not something Robin missed.
      expect(mail.body.encoded).to include("optional")
    end

    it "explains the paper flow for a physical document" do
      doc = create(:custom_document, :optional, :physical, :dual_signer, event: event, name: "Hiking Waiver")

      mail = described_class.optional_document_added(
        guardian_participant_event: guardian_participant_event, custom_document: doc
      )

      expect(mail.body.encoded).to include("uploads a photo")
    end

    it "sends nothing while guardian invites are locked" do
      event.update!(guardian_invites_locked: true)
      doc = create(:custom_document, :optional, :minors_only, event: event)

      mail = described_class.optional_document_added(
        guardian_participant_event: guardian_participant_event, custom_document: doc
      )

      expect(mail.message).to be_a(ActionMailer::Base::NullMail)
    end
  end

  describe "#waiver_reset" do
    let(:event) { create(:event) }
    let(:participant_event) { create(:participant_event, event: event) }
    let(:guardian_participant_event) do
      create(:guardian_participant_event, participant_event: participant_event)
    end

    # Expiry is measured from invite_token_sent_at alone, so a reset sent after
    # the original invite aged out has to restart the window — otherwise the
    # link in this very email 404s the moment the guardian clicks it.
    it "restarts the invite window so the emailed link still resolves" do
      guardian_participant_event.generate_invite_token!
      guardian_participant_event.update!(
        invite_token_sent_at: (GuardianParticipantEvent::INVITE_VALIDITY + 1.day).ago
      )

      described_class.waiver_reset(
        guardian_participant_event: guardian_participant_event,
        waiver_type: :waiver
      ).deliver_now

      guardian_participant_event.reload
      expect(guardian_participant_event.invite_expired?).to be(false)
      expect(
        GuardianParticipantEvent.find_by_invite_token!(guardian_participant_event.invite_token)
      ).to eq(guardian_participant_event)
    end
  end
  describe "#waiver_dates_changed" do
    let(:event) { create(:event) }
    let(:participant_event) { create(:participant_event, event: event) }
    let(:guardian_participant_event) do
      create(:guardian_participant_event, participant_event: participant_event)
    end

    it "names every re-issued waiver and the new dates in one email" do
      mail = described_class.waiver_dates_changed(
        guardian_participant_event: guardian_participant_event,
        waiver_types: [ :waiver, :freedom_waiver ]
      )

      expect(mail.subject).to include("Waiver and Freedom Waiver")
      expect(mail.text_part.body.to_s).to include(event.formatted_date_range)
      expect(mail.text_part.body.to_s).to include("signs their part of the Waiver first")
    end

    it "restarts the invite window so the emailed link still resolves" do
      guardian_participant_event.generate_invite_token!
      guardian_participant_event.update!(
        invite_token_sent_at: (GuardianParticipantEvent::INVITE_VALIDITY + 1.day).ago
      )

      described_class.waiver_dates_changed(
        guardian_participant_event: guardian_participant_event,
        waiver_types: [ :freedom_waiver ]
      ).deliver_now

      expect(guardian_participant_event.reload.invite_expired?).to be(false)
    end
  end

  describe "the sender of emails about a portal link" do
    let(:event) { create(:event, name: "Lantern, Exampleton", support_email: "lantern@hackclub.com") }
    let(:guardian_participant_event) do
      create(:guardian_participant_event, participant_event: create(:participant_event, event: event))
    end

    it "is the event's address whatever the event is called" do
      mails = [
        described_class.fresh_link(guardian_participant_event: guardian_participant_event),
        described_class.contact_details_changed(guardian_participant_event: guardian_participant_event,
          email: "old@example.com", changed: %w[email])
      ]

      mails.each do |mail|
        expect(mail.from).to eq([ "lantern@hackclub.com" ])
        expect(mail[:from].display_names).to eq([ "Hack Club Lantern, Exampleton" ])
      end
    end
  end
end
