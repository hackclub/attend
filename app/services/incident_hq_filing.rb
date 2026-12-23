# Files a confidential report to HQ for an event incident logged at S0 or S1.
#
# Organizers don't choose to involve HQ: every serious log entry lands in the
# /admin/incidents queue for staff to triage, with the same notifications a
# public /incident submission triggers (email, Slack, confirmation text,
# emergency calls). The organizer keeps their incident log entry, and the
# IncidentReport links back to it. S2 and S3 entries only show in the queue's
# incident log tab. Filing twice is a no-op that returns the existing report.
class IncidentHqFiling
  LEVELS = %w[s0 s1].freeze

  # Whether an incident at this level must be filed with HQ.
  def self.required_for?(incident)
    LEVELS.include?(incident.severity.to_s)
  end

  # The filing that saving this incident has to come with, on any surface: it
  # is logged at S0 or S1, or raised to either, and has no report yet. nil
  # when none is due. Call it before saving.
  def self.due_for(incident, user:, **fields)
    return unless required_for?(incident)
    # An edit files only when it moves the level into S0/S1, so closing an
    # S0 logged before filing was automatic doesn't demand a report now.
    return if incident.persisted? && (incident.filed_with_hq? || !incident.severity_changed?)

    new(incident: incident, user: user, **fields)
  end

  # Checks the entry and, when one is due, its HQ report before anything is
  # saved, so the organizer sees every problem at once and a log entry is
  # never left at S0/S1 without a report.
  def self.valid_with_incident?(filing, incident)
    incident_ok = incident.valid?
    return incident_ok unless filing

    filing_ok = filing.valid?
    filing.errors.full_messages.each { |m| incident.errors.add(:base, "HQ report: #{m}") } unless filing_ok
    incident_ok && filing_ok
  end

  CATEGORY_TO_INCIDENT_TYPE = {
    "medical" => "medical_emergency",
    "safeguarding" => "event_safety",
    "behavior" => "event_safety",
    "other" => "other"
  }.freeze

  attr_reader :incident, :user

  def initialize(incident:, user:, emergency_services_called: false, reporter_phone: nil)
    @incident = incident
    @user = user
    @emergency_services_called = ActiveModel::Type::Boolean.new.cast(emergency_services_called) || false
    @reporter_phone = reporter_phone.presence
  end

  def report
    @report ||= existing_report || build_report
  end

  # Checks the report without saving it, so a form can show HQ-side errors
  # (a missing callback number, say) before the incident is saved.
  def valid?
    report.persisted? || report.valid?
  end

  def errors
    report.errors
  end

  def call
    return report if report.persisted?

    report.incident = incident
    if report.save
      incident.association(:hq_report).target = report
      report.dispatch_notifications!
    end
    report
  rescue ActiveRecord::RecordNotUnique
    # Two saves raced to file the same incident; the unique index on
    # incident_reports.incident_id let one through. That one stands.
    @report = existing_report
  end

  private

  # The incident may have been loaded before an earlier filing, so ask the
  # database rather than the association cache.
  def existing_report
    return unless incident.persisted?

    IncidentReport.find_by(incident_id: incident.id)
  end

  def build_report
    IncidentReport.new(
      incident: incident,
      event: incident.event,
      user: user,
      reporter_name: user.display_name_or_fallback,
      reporter_email: user.email,
      reporter_phone: @reporter_phone || user_phone,
      reporter_role: user.global_admin? ? "hq_employee" : "event_point_of_contact",
      incident_type: CATEGORY_TO_INCIDENT_TYPE.fetch(incident.category.to_s, "other"),
      priority: incident.severity.presence || IncidentLevel::DEFAULT,
      emergency_services_called: @emergency_services_called,
      summary: incident.summary.presence || "#{incident.category.to_s.humanize} incident at #{incident.event.name}",
      details: details
    )
  end

  def user_phone
    user.oidc_claims&.dig("phone_number").presence
  end

  def details
    parts = [ incident.details.presence || "(no details recorded)" ]
    parts << "Location: #{incident.location}" if incident.location.present?
    parts << "Occurred at: #{incident.local_time(:occurred_at).strftime('%Y-%m-%d %H:%M %Z')}" if incident.occurred_at.present?
    parts << "Actions taken so far:\n#{incident.actions_taken}" if incident.actions_taken.present?
    parts << "Level logged by the organizer: #{IncidentLevel.label(incident.severity)}"
    parts.join("\n\n")
  end
end
