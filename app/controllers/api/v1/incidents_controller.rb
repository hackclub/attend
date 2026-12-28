module Api
  module V1
    # The event incident log for the mobile app: the same records, rules and
    # side effects as Admin::IncidentsController, as JSON. Access is
    # IncidentPolicy's, which reads the event from Current.event.
    class IncidentsController < BaseController
      include Pundit::Authorization
      include Api::V1::ApiAuditing

      before_action :reject_api_key_auth
      before_action :set_paper_trail_whodunnit
      before_action :set_event
      before_action :set_incident, only: [ :show, :update, :escalate ]

      def index
        authorize Incident
        incidents = policy_scope(@event.incidents)
          .includes(:reported_by, :participants, :hq_report)
          .order(created_at: :desc)

        render json: { incidents: incidents.map { |incident| incident_summary_json(incident) } }
      end

      # What the new and edit forms offer: the scale, the pick lists, and the
      # people on this event an incident can name. Any role may log an incident,
      # but read-only staff don't see who is registered, so they get no
      # participants to pick from.
      def options
        authorize Incident, :create?

        render json: {
          categories: Incident.categories.keys.map { |c| { value: c, label: c.humanize } },
          levels: IncidentLevel::LEVELS.map { |level| level_json(level) },
          statuses: Incident.statuses.keys.map { |s| { value: s, label: s.humanize } },
          roles: EventRoleAssignment.roles.keys.map { |r| { value: r, label: r.humanize } },
          default_visible_to_roles: Incident::DEFAULT_VISIBLE_TO_ROLES,
          default_severity: IncidentLevel::DEFAULT,
          emergency_level: IncidentLevel::EMERGENCY,
          participants: nameable_participant_events.map do |pe|
            { id: pe.id, name: pe.participant.display_name, email: pe.participant.email }
          end,
          staff: @event.event_role_assignments.includes(:user).map(&:user).uniq.sort_by(&:display_name_or_fallback).map do |user|
            { id: user.id, name: @event.worker_hidden_from?(user, current_user) ? user.email : user.display_name_or_fallback, email: user.email }
          end,
          reporter_phone: current_user.oidc_claims&.dig("phone_number")
        }
      end

      def show
        authorize @incident
        render json: { incident: incident_json(@incident) }
      end

      def create
        incident = @event.incidents.build(incident_params)
        incident.reported_by = current_user
        authorize incident

        # Checked before anything is saved, as on the web form, so an S0/S1
        # entry is never left without its HQ report.
        filing = hq_filing_for(incident)
        return render_validation_errors(incident) unless IncidentHqFiling.valid_with_incident?(filing, incident)
        return render_validation_errors(incident) unless incident.save

        audit_api_change!(:record_create, incident)
        report = filing&.call

        render json: {
          incident: incident_json(incident.reload),
          notice: create_notice(filing, report)
        }, status: :created
      end

      def update
        authorize @incident

        return render_validation_errors(@incident) unless @incident.assign_with_links(incident_params)

        changes = @incident.changes.except("updated_at")
        # Raising an entry to S0 or S1 files it with HQ, as logging it there does.
        filing = hq_filing_for(@incident)
        return render_validation_errors(@incident) unless IncidentHqFiling.valid_with_incident?(filing, @incident)
        return render_validation_errors(@incident) unless @incident.save

        audit_api_change!(:record_update, @incident)
        report = filing&.call
        if @incident.slack_message_ts.present? && changes.any?
          SendIncidentUpdateToSlackJob.perform_later(@incident.id, current_user.id, changes)
        end

        notice = report&.persisted? ? "Incident updated and filed with Hack Club HQ." : "Incident was successfully updated."
        render json: { incident: incident_json(@incident.reload), notice: notice }
      end

      # Organizers no longer escalate: S0 and S1 entries are filed with HQ on
      # save, and only HQ staff send reports on to the fire department. Older
      # app builds still call this, so tell them why it's gone.
      def escalate
        authorize @incident, :show?
        render json: {
          error: "Escalating to Hack Club HQ has been removed. S0 and S1 incidents are filed with HQ automatically when they're saved.",
          incident: incident_json(@incident)
        }, status: :gone
      end

      private

      def nameable_participant_events
        return ParticipantEvent.none unless current_user.can_view_participants?(@event)

        @event.participant_events.includes(:participant).order("participants.legal_first_name")
      end

      # Incidents are attributed to the person who logs them.
      def reject_api_key_auth
        return unless api_key_request?

        render json: { error: "API key is not authorized for incidents" }, status: :forbidden
      end

      def set_paper_trail_whodunnit
        PaperTrail.request.whodunnit = current_user&.id
      end

      def set_event
        @event = Event.find_by(id: params[:event_id]) || Event.find_by!(slug: params[:event_id])
        Current.event = @event
      end

      def set_incident
        @incident = @event.incidents.find(params[:id])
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

      # The callback number and emergency-services flag for an S0/S1 entry.
      # Older app builds send them as `escalation`.
      def hq_report_params
        fields = params[:hq_report].presence || params[:escalation].presence
        fields.is_a?(ActionController::Parameters) ? fields.permit(:emergency_services_called, :reporter_phone) : {}
      end

      def hq_filing_for(incident)
        IncidentHqFiling.due_for(incident, user: current_user, **hq_report_params.to_h.symbolize_keys)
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

      def render_validation_errors(record)
        render json: { error: record.errors.full_messages.to_sentence, errors: record.errors.full_messages },
          status: :unprocessable_entity
      end

      def level_json(level)
        {
          value: level.key,
          code: level.code,
          name: level.name,
          target: level.target,
          label: level.label,
          color: level.color,
          examples: level.examples
        }
      end

      def person_json(user)
        return nil unless user

        { id: user.id, name: user.display_name_or_fallback, email: user.email }
      end

      def hq_report_json(report)
        return nil unless report

        { id: report.id, status: report.status, created_at: report.created_at.iso8601 }
      end

      def incident_summary_json(incident)
        {
          id: incident.id,
          category: incident.category,
          severity: incident.severity,
          status: incident.status,
          summary: incident.summary,
          location: incident.location,
          occurred_at: incident.occurred_at&.iso8601,
          created_at: incident.created_at.iso8601,
          reported_by: person_json(incident.reported_by),
          participant_names: incident.participants.map { |p| p.preferred_name || p.legal_first_name },
          hq_report: hq_report_json(incident.hq_report)
        }
      end

      def incident_json(incident)
        policy = policy(incident)
        casework = policy.view_casework?
        participant_events = incident.incident_participants.includes(participant_event: :participant).map(&:participant_event)

        incident_summary_json(incident).merge(
          details: incident.details,
          actions_taken: casework ? incident.actions_taken : nil,
          visible_to_roles: incident.visible_to_roles.reject(&:blank?),
          medication_dispensed: casework ? incident.medication_dispensed? : nil,
          medications: (casework ? incident.medications : []).map { |m| { id: m.id, name: m.name, dose: m.dose, notes: m.notes } },
          participants: participant_events.map do |pe|
            participant = pe.participant
            {
              id: pe.id,
              name: "#{participant.preferred_name || participant.legal_first_name} #{participant.legal_last_name}",
              email: participant.email
            }
          end,
          # Picked by whoever filed it, so not a sign that they were there.
          helping_staff: incident.helping_staff.map { |user|
            hidden = @event.worker_hidden_from?(user, current_user)
            person_json(user).merge(hidden ? { name: user.email } : {})
          },
          timeline: casework ? timeline_json(incident) : [],
          permissions: {
            update: policy.update?,
            comment: policy.comment?,
            # Changing status from the comment box is an update.
            change_status: policy.update?,
            view_casework: casework,
            # Always false: organizers can't escalate any more. Kept so older
            # app builds hide their escalate button.
            escalate: false
          }
        )
      end

      # The casework timeline the web show page renders: every comment, plus
      # each version except the update a status-changing comment caused.
      def timeline_json(incident)
        comments = incident.comments.includes(:user).to_a
        status_change_times = comments.select { |c| c.new_status.present? }.map { |c| c.created_at.to_i }
        versions = incident.versions.reject { |v| v.event == "update" && status_change_times.include?(v.created_at.to_i) }
        actors = User.where(id: versions.map(&:whodunnit).compact.uniq).index_by { |u| u.id.to_s }

        items = comments.map { |c| [ c.created_at, comment_json(c) ] }
        items += versions.map do |version|
          actor = actors[version.whodunnit.to_s]
          [ version.created_at, {
            type: "change",
            id: version.id.to_s,
            action: version.event == "create" ? "created" : "updated",
            actor_name: actor&.display_name_or_fallback || "System",
            fields: (version.changeset || {}).keys.reject { |k| k == "updated_at" }.map(&:humanize),
            created_at: version.created_at.iso8601
          } ]
        end
        items.sort_by(&:first).reverse.map(&:last)
      end

      def comment_json(comment)
        from_slack = comment.source == "slack"
        {
          type: "comment",
          id: comment.id,
          body: comment.body,
          new_status: comment.new_status.presence,
          author_name: from_slack ? "Fire Dept (#{comment.slack_display_name.presence || comment.slack_user_id})" : comment.user&.display_name_or_fallback,
          source: comment.source,
          slack_url: from_slack ? "https://hackclub.slack.com/archives/#{comment.slack_channel_id}/p#{comment.slack_message_ts&.delete('.')}" : nil,
          created_at: comment.created_at.iso8601
        }
      end
    end
  end
end
