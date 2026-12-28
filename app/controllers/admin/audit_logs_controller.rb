module Admin
  class AuditLogsController < BaseController
    include IncidentAuditVisibility

    # What an event admin may read the history of: the event itself and what is
    # kept about the people registered for it. A version holds every past value
    # of the record, encrypted ones included, so anything else (accounts, bans,
    # the parts of an incident) is left to global admins, and so is any new
    # model until it's listed. The rows whose own policy is asked first, in
    # #can_view_audit_log?, are the last line; "Incident" has its own rule.
    HISTORY_RECORD_TYPES = %w[
      Event EventRoleAssignment EventVolunteer Message SlackBlast SlackBlastRecipient
      Participant ParticipantEvent Invitation Guardian GuardianParticipantEvent EmergencyContact
      Medical Dietary Accessibility SafeguardingInfo Consent RegistrationChangeRequest
      Travel TravelLeg Accommodation VisaLetterApplication VisaLetterInvitation
      Group GroupMembership SiblingGroup SiblingMembership
      Room RoomAssignment RoomingContext RoomingPlan RoomingRosterEntry RoomingEligibilityOption
      RoommatePreference RoommateExclusion
      IncidentComment Note Ticket TicketMessage
    ].freeze

    before_action :require_audit_access
    before_action :set_audit_log, only: [ :show ]

    def index
      @audit_logs = AuditLog.includes(:actor, :event).order(created_at: :desc)

      unless current_user.global_admin?
        @audit_logs = @audit_logs.where(event_id: administered_events.select(:id))
        @audit_logs = exclude_hidden_incident_logs(@audit_logs)
        @audit_logs = exclude_hidden_ticket_logs(@audit_logs)
      end

      if params[:event_id].present?
        @audit_logs = @audit_logs.where(event_id: params[:event_id])
      end

      if params[:user_id].present?
        @audit_logs = @audit_logs.where(actor_user_id: params[:user_id])
      end

      if params[:action_type].present?
        @audit_logs = @audit_logs.where(action: params[:action_type])
      end

      if params[:record_type].present?
        @audit_logs = @audit_logs.where(record_type: params[:record_type])
      end

      if params[:start_date].present?
        @audit_logs = @audit_logs.where("created_at >= ?", Date.parse(params[:start_date]).beginning_of_day)
      end

      if params[:end_date].present?
        @audit_logs = @audit_logs.where("created_at <= ?", Date.parse(params[:end_date]).end_of_day)
      end

      @audit_logs = @audit_logs.limit(500)
    end

    def show
      @record_in_reach = record_in_reach?(@audit_log)
      @record_versions = if can_view_record_history?(@audit_log)
        PaperTrail::Version
          .where(item_type: @audit_log.record_type, item_id: @audit_log.record_id)
          .order(created_at: :desc)
          .limit(50)
      else
        PaperTrail::Version.none
      end
    end

    # Raw PaperTrail feed across every record in the app. Versions carry no
    # event metadata, so this cannot be scoped to an event admin's events —
    # global admins only.
    def versions
      unless current_user.global_admin?
        return redirect_to admin_audit_logs_path, alert: "Only global admins can view raw record versions."
      end

      @versions = PaperTrail::Version.order(created_at: :desc)

      if params[:item_type].present?
        @versions = @versions.where(item_type: params[:item_type])
      end

      if params[:item_id].present?
        @versions = @versions.where(item_id: params[:item_id])
      end

      if params[:user_id].present?
        @versions = @versions.where(whodunnit: params[:user_id].to_s)
      end

      if params[:event].present?
        @versions = @versions.where(event: params[:event])
      end

      if params[:start_date].present?
        @versions = @versions.where("created_at >= ?", Date.parse(params[:start_date]).beginning_of_day)
      end

      if params[:end_date].present?
        @versions = @versions.where("created_at <= ?", Date.parse(params[:end_date]).end_of_day)
      end

      @versions = @versions.limit(500)

      whodunnit_ids = @versions.map(&:whodunnit).compact.uniq
      @users_by_id = User.where(id: whodunnit_ids).index_by(&:id)
    end

    private

    # The whole log isn't about any one event; filtered to the picked event,
    # it's that event's audit log (the link in its side nav).
    def event_page?
      super && params[:event_id] == current_event.id.to_s
    end

    def set_audit_log
      @audit_log = AuditLog.find(params[:id])

      unless can_view_audit_log?(@audit_log)
        redirect_to admin_audit_logs_path, alert: "You are not authorized to view this log."
      end
    end

    def can_view_audit_log?(audit_log)
      return true if current_user.global_admin?
      return false unless audit_log.event_id.present? && current_user.event_admin_for?(audit_log.event)

      # The same rows exclude_hidden_incident_logs lists: a reporter outside
      # the incident's roles can open the row for what they filed, and nothing
      # about the comments or edits that followed.
      case audit_log.record_type
      when "Incident"
        casework_incident_ids.include?(audit_log.record_id) ||
          (audit_log.record_create? && visible_incident_ids.include?(audit_log.record_id))
      when "IncidentComment"
        incident_id = IncidentComment.find_by(id: audit_log.record_id)&.incident_id
        incident_id.present? && casework_incident_ids.include?(incident_id)
      when "Ticket"
        ticket_visible?(Ticket.find_by(id: audit_log.record_id))
      when "TicketMessage"
        ticket_visible?(TicketMessage.find_by(id: audit_log.record_id)&.ticket)
      when "Note"
        note_visible?(Note.find_by(id: audit_log.record_id))
      else
        true
      end
    end

    # The record history is every version of the record, so on an incident it
    # is the timeline the incident page keeps from reporters.
    def can_view_record_history?(audit_log)
      return true if current_user.global_admin?
      return casework_incident_ids.include?(audit_log.record_id) if audit_log.record_type == "Incident"

      HISTORY_RECORD_TYPES.include?(audit_log.record_type) && record_in_reach?(audit_log)
    end

    # Some records belong to a person rather than to one registration, and hold
    # what they gave other events. An event reads them while they're part of a
    # registration there; its log keeps the entries after that ends.
    def record_in_reach?(audit_log)
      return true if current_user.global_admin?

      event = audit_log.event
      case audit_log.record_type
      when "Participant"
        event.participant_events.exists?(participant_id: audit_log.record_id)
      when "Guardian"
        guardian = Guardian.joins(:participant_events).find_by(id: audit_log.record_id, participant_events: { event_id: event.id })
        guardian.present? && Guardians::Update.editable_by?(current_user, guardian, event)
      when "SiblingGroup"
        SiblingGroup.for_event(event).exists?(id: audit_log.record_id)
      when "SiblingMembership"
        SiblingMembership.exists?(id: audit_log.record_id, participant_id: event.participant_events.select(:participant_id))
      else
        true
      end
    end

    def ticket_visible?(ticket)
      ticket.present? && policy(ticket).show?
    end

    # NotePolicy answers for the event being worked on. An audit entry is
    # opened from wherever, so ask it about the note's own.
    def note_visible?(note)
      note.present? && Current.set(event: note.event) { NotePolicy.new(current_user, note).show? }
    end

    # Work on a ticket used to be filed under whichever event the staff member
    # had picked, so an event's log can hold rows about other events' tickets.
    def exclude_hidden_ticket_logs(scope)
      hidden = Ticket.where.not(id: policy_scope(Ticket).select(:id)).select(:id)

      scope.where.not(record_type: "Ticket", record_id: hidden)
           .where.not(record_type: "TicketMessage", record_id: TicketMessage.where(ticket_id: hidden).select(:id))
           .where.not(record_type: "Note", record_id: Note.where(ticket_id: hidden).select(:id))
    end

    def require_audit_access
      return if current_user.global_admin?

      unless administered_events.exists?
        redirect_to admin_root_path, alert: "Only global admins or event admins can access audit logs."
      end
    end

    # User#event_admin_for? as a relation: a lesser role on an event doesn't
    # come with its audit log, whatever the person is elsewhere.
    def administered_events
      Event.where(id: current_user.event_role_assignments.where(role: :event_admin).select(:event_id))
           .or(Event.where(event_series_id: current_user.series_role_assignments.select(:event_series_id)))
    end
  end
end
