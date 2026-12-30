# frozen_string_literal: true

class ParticipantEventPolicy < ApplicationPolicy
  def index?
    has_event_role?
  end

  def table?
    has_event_role?
  end

  def show?
    can_view?
  end

  def create?
    user.global_admin? || has_role?("event_admin")
  end

  def update?
    can_edit?
  end

  # update? for staff-only surfaces such as MCP: the same roles, plus series
  # members, but not the participant's own claim on their record. Someone who
  # staffs one event is an ordinary participant at another.
  def staff_update?
    return true if user.global_admin?
    return false unless record.event && record.event == Current.event

    has_role?("event_admin", "ops", "limited") || user.series_member_for_event?(record.event)
  end

  def destroy?
    user.global_admin? || has_role?("event_admin")
  end

  # Withdrawing is reversible (#unwithdraw puts the registration back) and is
  # day-to-day work for whoever is running the event on the ground, so it sits
  # below the destroy? bar: ops and limited get it, unlike removing a
  # participant outright. Guarded on Current.event the way can_edit? is, since
  # has_role? only scopes the assignment lookup, not the record.
  def withdraw?
    return true if user.global_admin?
    return false unless record.event == Current.event

    has_role?("event_admin", "ops", "limited")
  end

  # Reinstating a rejected registration overrides someone's decision to turn
  # the participant away (sometimes for safeguarding reasons), so it sits at
  # the event-admin bar rather than withdraw?'s ops/limited one.
  def unreject?
    return true if user.global_admin?
    return false unless record.event == Current.event

    has_role?("event_admin")
  end

  # Rejecting is the same decision in the other direction.
  def reject?
    unreject?
  end

  # Whether this user may move the registration to new_status. That is staff's
  # call, never the participant's own, which update? alone would allow.
  # Anything into or out of rejected needs the event-admin bar on top.
  def change_status?(new_status)
    return staff_update? unless record.rejected? || new_status.to_s == "rejected"

    unreject?
  end

  # Merging pulls another Participant row's data (possibly from other events)
  # into this one and destroys it, so it stays global-admin-only.
  def merge_duplicate?
    user.global_admin?
  end

  # Clearing a bounce flag sends mail to an address Postmark said was dead.
  # Whoever clears it should have checked Postmark's suppression list first,
  # so it stays global-admin-only.
  def clear_email_bounce?
    user.global_admin?
  end

  def view_travel?
    return true if user.global_admin?
    return false unless record.event == Current.event
    has_role?("event_admin", "ops", "limited", "safeguarding_lead")
  end

  def update_travel?
    return true if user.global_admin?
    return false unless record.event == Current.event
    has_role?("event_admin", "ops", "limited")
  end

  def view_accommodation?
    return true if user.global_admin?
    return false unless record.event == Current.event
    has_role?("event_admin", "ops", "limited", "safeguarding_lead")
  end

  def update_accommodation?
    return true if user.global_admin?
    return false unless record.event == Current.event
    has_role?("event_admin", "ops", "limited")
  end

  # Opens the medical page. How much of the record it shows is up to
  # MedicalPolicy#show_full_details?.
  def view_medical?
    return true if user.global_admin?
    return false unless record.event == Current.event
    acts_as?("event_admin", "ops", "limited", "safeguarding_lead")
  end

  # Same bar as MedicalPolicy#update?: ops and limited can read, not change.
  def update_medical?
    return true if user.global_admin?
    return false unless record.event == Current.event
    acts_as?("event_admin", "safeguarding_lead")
  end

  def view_safeguarding?
    return true if user.global_admin?
    return false unless record.event == Current.event
    acts_as?("safeguarding_lead", "event_admin")
  end

  def update_safeguarding?
    return true if user.global_admin?
    return false unless record.event == Current.event
    # Guardian-dependent permissions must be changed by someone else, just
    # like access to the participant's own guardian portal.
    return false if user.staffing_own_registration?(record.participant)

    acts_as?("safeguarding_lead", "event_admin")
  end

  def view_consents?
    return true if user.global_admin?
    return false unless record.event == Current.event
    has_role?("event_admin", "safeguarding_lead", "ops", "limited")
  end

  # Opening a signed document, as opposed to seeing that it was signed. The
  # files carry the phone numbers and dates of birth filled in when they were
  # issued, so roles those are hidden from get the status only.
  def open_consent_documents?
    view_consents? && user.can_view_participant_pii?(record.event)
  end

  def reset_waiver?
    user.global_admin? || has_role?("event_admin")
  end

  def view_notes?
    return true if user.global_admin?
    return false unless record.event == Current.event
    has_role?("event_admin", "ops", "limited", "safeguarding_lead")
  end

  def resync_external?
    return true if user.global_admin?
    return false unless record.event == Current.event
    has_role?("event_admin")
  end

  def manage_guardians?
    return true if user.global_admin?
    return false unless record.event == Current.event
    has_role?("event_admin")
  end

  # Swapping a guardian for a different person (Guardians::Replace). It throws
  # away everything the old guardian signed, so it is held to global admins,
  # tighter than manage_guardians?.
  def replace_guardian?
    user.global_admin? || false
  end

  # Seeing or minting a guardian's portal link ("Copy portal link").
  # Whoever opens that link acts as the guardian and sees the contact details
  # and birthday some roles are kept from, so it goes to the event admins who
  # manage guardians and no other staff. Those who are registered themselves
  # never get their own guardian's: the portal is where that guardian consents
  # for them.
  def guardian_portal_link?
    return false if user.staffing_own_registration?(record.participant)

    manage_guardians?
  end

  class Scope < ApplicationPolicy::Scope
    def resolve
      return scope.none unless user

      if user.global_admin?
        scope.all
      elsif (event = Current.event)
        user_roles = user.event_role_assignments.where(event: event).pluck(:role)
        if user_roles.intersect?(%w[event_admin ops limited safeguarding_lead])
          scope.where(event: event)
        elsif user.participant
          scope.where(event: event, participant: user.participant)
        elsif user.guardian
          scope.where(event: event, id: user.guardian.participant_event_ids)
        else
          scope.none
        end
      else
        scope.none
      end
    end
  end

  private

  def can_view?
    return true if user.global_admin?
    # Owners and guardians can always view their own records
    return true if owns_record?
    return true if guardian_of_participant?
    # Staff can only view within their current event context
    return false unless record.event == Current.event

    has_role?("event_admin", "ops", "limited", "safeguarding_lead")
  end

  def can_edit?
    return true if user.global_admin?
    # Owners can always edit their own records
    return true if owns_record?
    # Staff can only edit within their current event context
    return false unless record.event == Current.event

    has_role?("event_admin", "ops", "limited")
  end

  def owns_record?
    user.participant && record.participant_id == user.participant.id
  end

  def guardian_of_participant?
    user.guardian && user.guardian.participant_event_ids.include?(record.id)
  end

  def has_event_role?
    return true if user.global_admin?

    user.any_event_role_for?(Current.event)
  end

  def has_role?(*roles)
    event = Current.event
    return false unless event

    user.event_role_assignments.exists?(event: event, role: roles)
  end

  # has_role?, with series members counted as event admins on every event in
  # their series.
  def acts_as?(*roles)
    return true if has_role?(*roles)

    roles.include?("event_admin") && Current.event.present? && user.series_member_for_event?(Current.event)
  end
end
