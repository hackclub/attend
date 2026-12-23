class EventPolicy < ApplicationPolicy
  def index?
    user.global_admin? || user.global_read_only? || user.self_serve_event_creator? ||
      user.event_role_assignments.exists? || user.series_role_assignments.exists?
  end

  def show?
    user.global_admin? || user.can_access_event?(record)
  end

  # Series members can create events inside their own series; the record must
  # carry the target event_series_id so membership can be checked here.
  # Holders of the self-serve events entitlement (User#self_serve_event_creator?)
  # can create standalone events; putting one in a series still takes
  # membership of it.
  #
  # An event creation invite is deliberately not a way in here: it is good for
  # one event, so it only counts where the create also uses it up
  # (Admin::EventsController#authorize_new_event).
  def create?
    return true if user.global_admin?

    in_series = record.is_a?(Event) && record.event_series_id.present?
    return user.series_member_for_event?(record) if in_series

    user.self_serve_event_creator?
  end

  # Any role on the event except read_only, which can look (show?) but not
  # change anything. This is the bar for the event's settings, broadcasts and
  # every other write that has no narrower policy of its own.
  def update?
    user.global_admin? || user.can_change_event?(record)
  end

  # An existing event's start, end and timezone. The start decides who is a
  # minor, and so who needs a guardian, so moving it is held to the ops bar
  # rather than update?.
  def change_dates?
    user.ops_for?(record)
  end

  # The support address is the sender of everything participants and guardians
  # get, so choosing whose address that is stays with event admins.
  def change_support_email?
    user.global_admin? || user.event_admin_for?(record)
  end

  def select?
    user.global_admin? || user.can_access_event?(record)
  end

  # Who may add, re-role and remove staff: global admins, this event's own
  # admins, and — through User#event_admin_for? — members of its series. Ops,
  # limited, safeguarding leads and read-only staff cannot (mirrors
  # Admin::EventStaffController#require_event_admin_access).
  def manage_staff?
    user.global_admin? || user.event_admin_for?(record)
  end

  # Adding people to an event is an event admin's call — every other role's
  # ROLE_DETAILS say "cannot add or remove participants". Covers the invite
  # form, the CSV import, and the API's POST /participants for signed-in users.
  # Series owners and organizers count as event admins (User#event_admin_for?).
  def invite_participants?
    user.global_admin? || user.event_admin_for?(record)
  end

  # An event API token can send invitations without any role check, so minting
  # one is the same privilege as inviting: event admins only. Narrower than
  # manage_integrations? on purpose — ops can run the rest of the page.
  def manage_api_tokens?
    user.global_admin? || user.event_admin_for?(record)
  end

  def regenerate_api_key?
    manage_api_tokens?
  end

  # Dismissing the date-change warning without regenerating (say, after fixing
  # a custom template by hand) stays with the Attend team.
  def clear_waiver_dates_warning?
    user.global_admin?
  end

  # Re-cloning the waiver templates with the new dates and re-issuing everyone's
  # waivers changes what participants are asked to sign, so it's held to the
  # same bar as the templates themselves (#manage_integrations?).
  def regenerate_waivers?
    manage_integrations?
  end

  # The Integrations & API page: waiver and custom document templates, DocuSeal
  # field mappings, Airtable sync, Slack, and event API tokens. Changing any of
  # these changes what participants are asked to sign or who can pull their
  # data, so it is held to the ops bar — event admins, ops, and series members.
  # Limited (local organizers), safeguarding leads, and read-only staff can
  # withdraw participants and work the event without it.
  def manage_integrations?
    user.ops_for?(record)
  end

  # Syncing the event's Slack channel invites every confirmed participant at
  # once and can email the rest, so it's held to the same bar as choosing the
  # channel (#manage_integrations?).
  def sync_slack_channel?
    manage_integrations?
  end

  # Visa letter applications carry passport-grade details (nationality,
  # place of birth, home address) for people who may never get a place, so
  # only event admins review them: not ops, limited or read-only staff.
  # Series owners and organizers count as event admins (User#event_admin_for?).
  def review_visa_letters?
    user.global_admin? || user.event_admin_for?(record)
  end

  def destroy?
    user.global_admin?
  end

  def withdraw?
    user.global_admin?
  end

  def manage_rooming?
    return true if user.global_admin?

    user.event_role_assignments.exists?(event: record, role: %w[event_admin ops limited]) ||
      user.series_member_for_event?(record)
  end

  # Changing people's travel: the roles ParticipantEventPolicy#update_travel?
  # lets edit it, so not safeguarding leads, and the event's series members.
  def manage_travel?
    return true if user.global_admin?

    user.event_role_assignments.exists?(event: record, role: %w[event_admin ops limited]) ||
      user.series_member_for_event?(record)
  end

  def manage_groups?
    return true if user.global_admin?

    user.event_role_assignments.exists?(event: record, role: %w[event_admin ops limited]) ||
      user.series_member_for_event?(record)
  end

  # "limited" is included: the controller redacts dates of birth and addresses
  # out of the payload for it (see Api::V1::ParticipantsController#include_pii?).
  # "read_only" still gets nothing.
  def api_participants?
    view_participants?
  end

  # Whether this person may see the event's participants at all, on any
  # surface: pages, API, MCP tools and live streams. Opening the event (show?)
  # is not enough, since read_only staff can do that.
  def view_participants?
    user.can_view_participants?(record)
  end

  # Who may see safeguarding records and the flags on them, for the event as a
  # whole (ParticipantEventPolicy#view_safeguarding? is the same rule for one
  # registration). Series members count as event admins.
  def view_safeguarding?
    user.global_admin? || user.event_admin_for?(record) || user.safeguarding_lead_for?(record)
  end

  # MedicalPolicy#show_full_details? for the event as a whole, so a table of
  # participants needn't ask it row by row.
  def view_full_medical_records?
    user.global_admin? || user.event_admin_for?(record) ||
      user.event_role_assignments.exists?(event: record, role: MedicalPolicy::FULL_DETAIL_ROLES)
  end

  class Scope < ApplicationPolicy::Scope
    # Global read-only staff hold read_only on every event, so they list
    # every event; what they can do on each is still read_only's.
    def resolve
      if user.global_admin? || user.global_read_only?
        scope.all
      else
        scope.where(id: user.event_role_assignments.select(:event_id))
             .or(scope.where(event_series_id: user.series_role_assignments.select(:event_series_id)))
      end
    end
  end
end
