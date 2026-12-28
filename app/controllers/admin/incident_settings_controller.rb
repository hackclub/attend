module Admin
  class IncidentSettingsController < BaseController
    global_page
    before_action { authorize IncidentReport, :manage_settings? }

    def show
      load_settings
    end

    def update
      if SendIncidentReportToSlackJob.fire_department_channel?(params[:incident_reports_slack_channel_id])
        return redirect_to admin_incident_report_settings_path,
          alert: "Nothing was saved. That's the fire department's Slack channel, and reports are confidential to HQ. Use a channel only HQ's responders are in."
      end

      Setting.incident_reports_slack_channel_id = params[:incident_reports_slack_channel_id]
      Setting.incident_reports_responder_user_ids = params[:responder_user_ids]
      Setting.incident_reports_custom_events = params[:incident_reports_custom_events]
      Setting.incident_reports_slack_work_objects = params[:incident_reports_slack_work_objects] == "1"

      redirect_to admin_incident_report_settings_path, notice: "Incident report settings updated."
    end

    private

    def load_settings
      @slack_channel_id = Setting.incident_reports_slack_channel_id
      @effective_channel_id = SendIncidentReportToSlackJob.channel_id
      @selectable_users = User.with_incident_reports_access.order(:name)
      @selected_user_ids = Setting.incident_reports_responder_user_id_list
      @responders = Setting.incident_responders
      @custom_events = Setting.incident_reports_custom_events
      @slack_work_objects = Setting.incident_reports_slack_work_objects?
    end
  end
end
