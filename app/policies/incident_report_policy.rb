# Reports to HQ are confidential: only global admins picked for them (see
# User#incident_reports_access?) read, comment on, or configure them, or send
# them on to the fire department channel. Other global admins and the global
# read-only role get nothing here. Organizers see at most the status of a
# report filed from their incident log, and that goes through IncidentPolicy
# on the incident side.
class IncidentReportPolicy < ApplicationPolicy
  def index?
    incident_reports_access?
  end

  def show?
    incident_reports_access?
  end

  def comment?
    incident_reports_access?
  end

  def manage_settings?
    incident_reports_access?
  end

  # HQ staff only, never organizers: posting to the fire department channel
  # is a triage decision.
  def escalate_to_fire_department?
    incident_reports_access?
  end

  class Scope < ApplicationPolicy::Scope
    def resolve
      user&.incident_reports_access? ? scope.all : scope.none
    end
  end

  private

  def incident_reports_access?
    user&.incident_reports_access? || false
  end
end
