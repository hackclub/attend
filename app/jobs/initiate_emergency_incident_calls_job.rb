# Rings everyone on HQ's emergency list about an S0 report.
#
# A burst of reports rings them once, not once each: a report that comes in
# within GROUPING_WINDOW of the last round waits out the rest of it, then one
# round covers everything still waiting, and the call says how many there are
# (Twilio::IncidentCallsController). The email and the Slack post don't wait.
#
# The other reports in a round rely on it, so a round in which nobody could be
# rung is tried again, and a job stopped halfway rings again when it is rerun.
class InitiateEmergencyIncidentCallsJob < ApplicationJob
  queue_as :default

  GROUPING_WINDOW = 2.minutes
  # How far back a round looks for reports still waiting to be rung about.
  WAITING_LIMIT = 15.minutes
  # How often, and how soon, a round that reached nobody is tried.
  MAX_ATTEMPTS = 5
  RETRY_DELAY = 30.seconds

  def perform(incident_report_id, attempt = 1)
    report = IncidentReport.find(incident_report_id)
    return unless report.emergency?

    # This job's own round, cut short (by a deploy, say) before everyone was rung.
    interrupted = report.emergency_calls_placed_at.present? && report.emergency_calls_job_id == job_id
    return if report.emergency_calls_placed_at.present? && !interrupted
    return unless Setting.twilio_enabled?

    phones = Setting.incident_reports_emergency_phone_list
    return if phones.empty?

    from = Setting.twilio_from_number.presence || ENV["TWILIO_FROM_NUMBER"]
    sid = Rails.application.credentials.dig(:twilio, :account_sid) || ENV["TWILIO_ACCOUNT_SID"]
    token = Rails.application.credentials.dig(:twilio, :auth_token) || ENV["TWILIO_AUTH_TOKEN"]

    unless from.present? && sid.present? && token.present?
      Rails.logger.warn("[EmergencyCall] Twilio not configured; skipping calls for report #{report.id}")
      return
    end

    outcome, time = interrupted ? [ :ring, report.emergency_calls_placed_at ] : start_round(report)
    return if outcome == :covered
    return self.class.set(wait_until: time).perform_later(report.id, attempt) if outcome == :wait

    client = Twilio::REST::Client.new(sid, token)
    placed = 0

    begin
      phones.each do |entry|
        client.calls.create(to: entry[:phone], from: from, url: voice_url(report, entry[:name]))
        placed += 1
      # TwilioError covers a refusal from Twilio and a dropped connection.
      # Either way the other phones still get rung.
      rescue Twilio::REST::TwilioError, Faraday::Error => e
        Rails.logger.error("[EmergencyCall] Call to #{entry[:phone]} failed: #{e.message}")
      end
      report.update_columns(emergency_calls_job_id: nil)
    ensure
      retry_round(report, time, attempt) if placed.zero?
    end
  end

  private

  # Nobody's phone rang. The reports go back to waiting, so the next report's
  # round takes them along if it comes before this one's next try.
  def retry_round(report, time, attempt)
    IncidentReport.where(emergency_calls_placed_at: time).update_all(emergency_calls_placed_at: nil, emergency_calls_job_id: nil)
    if attempt < MAX_ATTEMPTS
      self.class.set(wait: RETRY_DELAY).perform_later(report.id, attempt + 1)
    else
      Rails.logger.error("[EmergencyCall] Nobody could be rung about report #{report.id} in #{attempt} attempts")
    end
  end

  # Under a lock, so jobs running at the same time agree on who rings. One of
  #   [ :ring, time ]     this job rings, for every report now marked with time
  #   [ :wait, time ]     a round just went out; try again at time
  #   [ :covered, nil ]   another job's round took this report along
  def start_round(report)
    IncidentReport.transaction do
      IncidentReport.connection.execute("SELECT pg_advisory_xact_lock(hashtext('emergency_incident_calls'))")
      next [ :covered, nil ] if report.reload.emergency_calls_placed_at.present?

      now = Time.current.floor(6)
      last_round = IncidentReport.where(emergency_calls_placed_at: (now - GROUPING_WINDOW)..).maximum(:emergency_calls_placed_at)
      next [ :wait, last_round + GROUPING_WINDOW ] if last_round

      waiting = IncidentReport.open.where(priority: IncidentLevel::EMERGENCY, emergency_calls_placed_at: nil, created_at: (now - WAITING_LIMIT)..)
      waiting.or(IncidentReport.where(id: report.id)).update_all(emergency_calls_placed_at: now)
      report.update_columns(emergency_calls_job_id: job_id)
      [ :ring, now ]
    end
  end

  def voice_url(report, name)
    opts =
      if ENV["TWILIO_PUBLIC_HOST"].present?
        { host: ENV["TWILIO_PUBLIC_HOST"], protocol: "https" }
      else
        Rails.application.config.action_mailer.default_url_options.presence ||
          { host: "attend.hackclub.com", protocol: "https" }
      end
    Rails.application.routes.url_helpers.twilio_incident_voice_url(report, name: name.presence, **opts)
  end
end
