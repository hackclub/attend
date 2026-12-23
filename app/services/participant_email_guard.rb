# Whether staff or an integration may put a different email on a participant.
#
# The address is what onboarding finds an unclaimed record by, so whoever
# chooses it chooses which Hack Club account gets the whole record: every
# event's registration, health details and guardians included. That is only for
# someone who can already see all of it.
#
# - A record with an account keeps the email of that account, which follows Hack
#   Club Auth at each sign-in.
# - A record registered at an event the caller doesn't run is not theirs to
#   move.
# - Ops, limited staff and API keys can't read everything on a registration, so
#   they correct the address only while there is nothing on file they'd be
#   handing over. Event admins and series members can correct it regardless.
#
# Global admins may do any of it.
#
# The legal name and birthday have a rule of their own: see
# #refused_identity_fields.
class ParticipantEmailGuard
  # Roles that may edit a participant at all (ParticipantEventPolicy#update?).
  EDITOR_ROLES = %w[event_admin ops limited].freeze

  HAS_ACCOUNT = "can't be changed here. This person has signed in with Hack Club, so they change it on their " \
    "Hack Club account and then sign in to Attend again."
  REGISTERED_ELSEWHERE = "can't be changed here because this person is also registered for events you don't run. " \
    "Email attend@hackclub.com to have it corrected."
  DETAILS_ON_FILE = "can only be changed by an event admin, because this person's registration already has " \
    "personal details on it."

  IDENTITY_SHARED = "can't be changed here because this person is also registered for events you don't run. " \
    "Email attend@hackclub.com to have it corrected."

  IDENTITY_OWN = "can't be changed here because this is your own registration, so another admin has to do it."

  # +within+ narrows the caller to some events, e.g. an MCP connection's.
  def self.for_user(user, within: nil)
    editable = Event.where(id: user.event_role_assignments.where(role: EDITOR_ROLES).select(:event_id))
    admin = user.event_admin_events
    editable = editable.or(Event.where(id: admin.select(:id)))
    return new(editable: editable, admin: admin, trusted: user.global_admin?, user: user) if within.nil?

    new(editable: editable.where(id: within), admin: admin.where(id: within), user: user)
  end

  def self.for_api_key(events)
    new(editable: events, admin: Event.none)
  end

  def initialize(editable:, admin:, trusted: false, user: nil)
    @editable = editable
    @admin = admin
    @trusted = trusted
    @user = user
  end

  # Why the email can't become +email+, worded to follow "Email", or nil when
  # it can. nil too when it wouldn't change.
  def refusal(participant, email)
    return if @trusted

    email = Participant.normalize_value_for(:email, email)
    return if email.blank? || email == participant.email_in_database

    if participant.user
      return if email == participant.user.email

      HAS_ACCOUNT
    elsif participant.registered_outside?(@editable)
      REGISTERED_ELSEWHERE
    elsif participant.registered_outside?(@admin) && participant.details_on_file?
      DETAILS_ON_FILE
    end
  end

  # Which of the legal name and birthday changes waiting on +participant+ the
  # caller may not make. Other events' registrations rest on both (the birthday
  # decides whether a guardian has to sign), so someone who runs only some of
  # their upcoming events can add one that's missing but not replace it. Nor can
  # staff replace their own. #identity_refusal is the reason, worded to follow
  # the field.
  def refused_identity_fields(participant)
    return [] if @trusted

    changed = participant.identity_fields_on_file.select { |field| participant.will_save_change_to_attribute?(field) }
    return changed if changed.empty? || own_registration?(participant)

    elsewhere = participant.participant_events.active.where.not(event_id: @editable.select(:id))
    elsewhere.where(event_id: Event.not_ended.select(:id)).exists? ? changed : []
  end

  def identity_refusal(participant)
    own_registration?(participant) ? IDENTITY_OWN : IDENTITY_SHARED
  end

  private

  def own_registration?(participant)
    @user.present? && @user.staffing_own_registration?(participant)
  end
end
