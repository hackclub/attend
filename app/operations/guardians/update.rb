module Guardians
  # Corrects a guardian's details on one registration's guardian link.
  #
  # A changed email kills every unfinished registration's portal link that
  # went to the old address. Completed registrations keep their links.
  # A Guardian row is shared by every registration it is linked to, so the
  # change reaches siblings too. The contact details on it are what lets the
  # guardian into every one of those registrations' portals, so a row that
  # another event's registrations link to can only be changed by an admin of
  # that event as well. The old address is told when the email or phone changes,
  # as it is when the guardian changes them in the portal.
  #
  # Held to ParticipantEventPolicy#manage_guardians? (event admins) and to PII
  # access. The admin UI may waive the policy for non-login corrections only;
  # changing an email or phone can redirect portal authority, so that always
  # needs guardian-management permission, regardless of the caller's waiver.
  class Update < ApplicationOperation
    include LinkLookup

    audit_actions :record_update

    SHARED_MESSAGE = "This guardian is also linked to a registration at another event, so only someone who is an admin there too can change their details.".freeze

    OUTSIDE_CONNECTION = "This guardian is also linked to a registration at an event this connection can't reach, so it can't change their details.".freeze

    OWN_REGISTRATION = "This is the guardian on your own registration, so another admin has to change their details.".freeze

    # The portal is where a guardian consents, and their contact details are
    # what opens it, so staff can't change those of their own guardian. A row
    # is shared, so this holds from a sibling's registration too.
    def self.own_guardian?(user, guardian)
      user.present? && guardian.participants.any? { |participant| user.staffing_own_registration?(participant) }
    end

    # Whether this person may see and change the guardian's details from this event.
    def self.editable_by?(user, guardian, event)
      guardian.events_other_than(event).all? { |other| user&.event_admin_for?(other) }
    end

    # For staff changes, straight after link.guardian was saved.
    def self.tell_old_address(link)
      changes = link.guardian.previous_changes
      # A first phone number replaces nothing, so there is nobody to warn.
      changed = changes.slice("email", "phone").select { |_, (was, _)| was.present? }.keys
      return if changed.empty?

      old_email = changes["email"]&.first || link.guardian.email
      ActiveRecord.after_all_transactions_commit do
        GuardianMailer.contact_details_changed(guardian_participant_event: link, email: old_email, changed: changed,
          by_staff: true).deliver_later
      end
    end

    # `guardian_participant_event` is the link or its id. `within` holds the
    # caller to some events' ids, e.g. an MCP connection's; nil is no limit.
    def initialize(context, participant_event:, guardian_participant_event:, attributes:, require_policy: true, within: nil)
      super(context)
      @require_policy = require_policy
      @participant_event = participant_event
      @link_reference = guardian_participant_event
      @attributes = attributes.to_h.stringify_keys
      @within = within
    end

    def precheck
      authorize!(@participant_event, :manage_guardians?) if @require_policy || portal_contact_changed?

      unless context.can_view_pii?
        return failure(:pii_restricted, "Your role can't edit guardian contact details.")
      end

      unless self.class.editable_by?(context.user, guardian, @participant_event.event)
        return failure(:linked_to_other_event, SHARED_MESSAGE)
      end

      return failure(:own_registration, OWN_REGISTRATION) if self.class.own_guardian?(context.user, guardian)

      if @within && guardian.events_other_than(@participant_event.event).where.not(id: @within).exists?
        return failure(:outside_connection, OUTSIDE_CONNECTION)
      end

      return failure(:nothing_to_update, "Nothing to update.") if @attributes.empty?

      # A guardian can't share the participant's phone (the email check lives
      # on the model).
      return unless shares_participant_phone?

      guardian.errors.add(:phone, "cannot be the same as the participant's phone number")
      failure(:phone_matches_participant, "Guardian phone cannot be the same as the participant's phone number.",
        record: guardian)
    end

    private

    def portal_contact_changed?
      email_changed = @attributes.key?("email") && EmailAddress.normalize(@attributes["email"]) != guardian.email
      phone = @attributes["phone"]
      phone_changed = @attributes.key?("phone") && (PhoneNormalizer.normalize(phone) || phone.presence) != guardian.phone.presence
      email_changed || phone_changed
    end

    def shares_participant_phone?
      participant_phone = @participant_event.participant.phone
      return false if @attributes["phone"].blank? || participant_phone.blank?

      PhoneNormalizer.normalize(@attributes["phone"]) == participant_phone
    end

    def perform
      old_email = guardian.email
      guardian.update!(@attributes)

      # Revoke rather than just unstamp: the old link went to the wrong
      # address, and clearing invite_token_sent_at alone leaves its token live
      # and makes the next invite resend the same URL.
      changes = guardian.previous_changes.except("created_at", "updated_at")
      revoked = false
      if guardian.email != old_email
        guardian.guardian_participant_events.where.not(status: :completed).find_each do |affected_link|
          affected_link.revoke_invite_token!
          revoked = true
        end
      end
      self.class.tell_old_address(link)

      audit!(:record_update, guardian, changed_fields: changes, metadata: {
        participant_event_id: @participant_event.id,
        guardian_participant_event_id: link.id,
        invite_revoked: revoked
      })
      success(link)
    end
  end
end
