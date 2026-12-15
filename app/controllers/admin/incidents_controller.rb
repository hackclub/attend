module Admin
  class IncidentsController < BaseController
    before_action :require_event_selected
    before_action :set_incident, only: [ :show, :edit, :update ]

    def index
      @incidents = policy_scope(current_event.incidents).includes(:reported_by, :participants, :hq_report).order(created_at: :desc)
    end

    def show
      authorize @incident
    end

    def new
      @incident = current_event.incidents.build(visible_to_roles: Incident::DEFAULT_VISIBLE_TO_ROLES)
      authorize @incident
    end

    def create
      @incident = current_event.incidents.build(incident_params)
      @incident.reported_by = current_user
      authorize @incident

      filing = hq_filing_for(@incident)
      return render :new, status: :unprocessable_entity unless valid_with_filing?(filing)

      if @incident.save
        report = filing&.call
        redirect_to admin_event_incident_path(current_event, @incident), notice: create_notice(filing, report)
      else
        render :new, status: :unprocessable_entity
      end
    end

    def edit
      authorize @incident
    end

    def update
      authorize @incident

      @incident.assign_attributes(incident_params)
      # Raising an entry to S0 or S1 files it with HQ, the same as logging it
      # there.
      filing = hq_filing_for(@incident)
      return render :edit, status: :unprocessable_entity unless valid_with_filing?(filing)

      if @incident.save
        filing&.call
        # Read after saving: the form's occurred_at is only moved onto the
        # event's clock during validation (EventLocalTimes), so the pre-save
        # diff would report an unchanged time as edited.
        changes = @incident.saved_changes.except("updated_at", "times_in_event_zone")
        if @incident.slack_message_ts.present? && changes.any?
          SendIncidentUpdateToSlackJob.perform_later(@incident.id, current_user.id, changes)
        end
        notice = filing&.report&.persisted? ? "Incident updated and filed with Hack Club HQ." : "Incident was successfully updated."
        redirect_to admin_event_incident_path(current_event, @incident), notice: notice
      else
        render :edit, status: :unprocessable_entity
      end
    end

    private

    def set_incident
      @incident = current_event.incidents.find(params[:id])
    end

    def incident_params
      params.require(:incident).permit(
        :category,
        :severity,
        :status,
        :summary,
        :details,
        :actions_taken,
        :location,
        :occurred_at,
        :medication_dispensed,
        visible_to_roles: [],
        medications_attributes: [ :id, :name, :dose, :notes, :_destroy ],
        participant_event_ids: [],
        helping_staff_ids: []
      )
    end

    # The callback number and emergency-services flag the form shows for S0
    # and S1. Old clients sent them as `escalation`.
    def hq_report_params
      fields = params[:hq_report].presence || params[:escalation].presence
      fields.is_a?(ActionController::Parameters) ? fields.permit(:emergency_services_called, :reporter_phone) : {}
    end

    # An IncidentHqFiling when this save has to file the entry with HQ: it is
    # logged at S0 or S1, or raised to either, and has no report yet.
    def hq_filing_for(incident)
      return unless IncidentHqFiling.required_for?(incident)
      # An edit files only when it moves the level into S0/S1, so closing an
      # S0 logged before filing was automatic doesn't demand a report now.
      return if incident.persisted? && (incident.filed_with_hq? || !incident.severity_changed?)

      IncidentHqFiling.new(incident: incident, user: current_user, **hq_report_params.to_h.symbolize_keys)
    end

    # Checks the entry and, when one is due, its HQ report before anything is
    # saved, so the organizer sees every problem at once and a log entry is
    # never left at S0/S1 without a report.
    def valid_with_filing?(filing)
      incident_ok = @incident.valid?
      return incident_ok unless filing

      filing_ok = filing.valid?
      filing.errors.full_messages.each { |m| @incident.errors.add(:base, "HQ report: #{m}") } unless filing_ok
      incident_ok && filing_ok
    end

    def create_notice(filing, report)
      if report&.persisted?
        "Incident logged and filed with Hack Club HQ."
      elsif filing
        "Incident logged, but the HQ report couldn't be filed. Contact Hack Club HQ directly."
      else
        "Incident was successfully created."
      end
    end
  end
end
