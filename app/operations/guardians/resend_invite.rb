module Guardians
  # Emails a guardian their portal invite again.
  #
  # ParticipantEventPolicy#manage_guardians? on every surface. Refused while
  # the event has guardian invites locked, while the participant still has to
  # verify their identity, and for an address that is bouncing.
  #
  # The link already out there dies now, and the email carries a new one: a
  # resend is often because the old link went astray.
  class ResendInvite < ApplicationOperation
    include LinkLookup

    IDENTITY_UNVERIFIED = "The participant has to verify their identity with Hack Club Auth before their guardian can be invited.".freeze

    audit_actions :resend_guardian_invite

    # `guardian_participant_event` is the link or its id.
    def initialize(context, participant_event:, guardian_participant_event:)
      super(context)
      @participant_event = participant_event
      @link_reference = guardian_participant_event
    end

    def precheck
      authorize!(@participant_event, :manage_guardians?)

      event = @participant_event.event
      if event.guardian_invites_locked?
        return failure(:invites_locked, "Guardian invites are currently locked for #{event.name}.")
      end

      if @participant_event.guardian_waiting_for_identity_verification?
        return failure(:identity_unverified, IDENTITY_UNVERIFIED)
      end

      return unless guardian.email_undeliverable?

      failure(:email_undeliverable, "#{guardian.email} is bouncing — correct the guardian's email before resending.")
    end

    private

    def perform
      sent_at_was = link.invite_token_sent_at
      link.revoke_invite_token!

      # Once the link's new state is committed: the job reads it, and a run
      # that rolls back must not email anyone.
      ActiveRecord.after_all_transactions_commit do
        GuardianMailer.invitation(guardian_participant_event: link).deliver_later
      end

      # Named fields only: the changeset also holds the token's digest, which
      # has no business in an audit row.
      audit!(:resend_guardian_invite, link,
        changed_fields: { "invite_token_sent_at" => [ sent_at_was, nil ] },
        metadata: { participant_event_id: @participant_event.id, token_rotated: true })
      success(link)
    end
  end
end
