class IncidentReport < ApplicationRecord
  include NormalizesPhoneNumbers
  has_paper_trail skip: [ :summary, :details ]

  self.implicit_order_column = "created_at"

  encrypts :summary, :details

  belongs_to :event, optional: true
  belongs_to :user, optional: true
  # Set when the report was filed from an S0/S1 event incident log entry
  # (IncidentHqFiling).
  belongs_to :incident, optional: true
  # The HQ staffer who posted this report to the fire department channel.
  belongs_to :fire_department_escalated_by, class_name: "User", optional: true

  # An event is "recent" (and so eligible for emergency priority + calls) if it
  # is upcoming, running, or ended within the last month. Custom events (not on
  # Attend) are historical, so they never qualify.
  EMERGENCY_EVENT_WINDOW = 1.month

  has_many :comments, class_name: "IncidentReportComment", dependent: :destroy

  has_many_attached :attachments

  MAX_ATTACHMENT_BYTE_SIZE = 25.megabytes
  MAX_ATTACHMENT_COUNT = 10

  ROLES = {
    "event_volunteer" => "Event Volunteer",
    "event_point_of_contact" => "Event Point of Contact",
    "hq_employee" => "Hack Club HQ Employee / Contractor",
    "parent" => "Parent",
    "participant" => "Participant"
  }.freeze

  INCIDENT_TYPES = {
    "event_safety" => "Event Safety / Conduct Issues",
    "medical_emergency" => "Medical Emergency",
    "hq_staff" => "Incident involving Hack Club Staff",
    # Key stays "other" for existing rows; the label says it's still a safety
    # report, because a bare "Other" is where support questions ended up.
    "other" => "Other safety or wellbeing concern"
  }.freeze

  # Priority uses the platform-wide IncidentLevel scale (S0–S3).
  PRIORITIES = IncidentLevel::LABELS

  enum :status, { open: "open", in_review: "in_review", resolved: "resolved" }

  scope :from_incident_log, -> { where.not(incident_id: nil) }

  normalizes_phone_number :reporter_phone

  validates :reporter_name, :reporter_email, :reporter_phone, presence: true
  # A safety report we can't call back on is close to useless.
  validates :reporter_phone, e164_phone: true, allow_blank: true
  validates :reporter_email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validates :reporter_role, presence: true, inclusion: { in: ROLES.keys }
  validates :incident_type, presence: true, inclusion: { in: INCIDENT_TYPES.keys }
  validates :priority, presence: true, inclusion: { in: PRIORITIES.keys }
  validates :summary, :details, presence: true

  validate :acceptable_attachments
  validate :event_or_custom_event_present

  before_validation :force_emergency_priority_if_services_called
  before_validation :downgrade_emergency_for_old_events

  def event_name
    event&.name || custom_event_name
  end

  def from_incident_log?
    incident_id.present?
  end

  # Whether the fire department channel has this report. Before escalation
  # became an HQ-only action, organizer escalations of conduct incidents
  # posted the incident log entry there directly, so those count too.
  def fire_department_escalated?
    fire_department_escalated_at.present? || incident&.slack_message_ts.present?
  end

  # The number is whatever the reporter typed, so it may be someone else's.
  # Past this many reports in a day naming one number, or from one account,
  # the confirmation text is skipped. The report itself is always taken.
  CONFIRMATION_TEXTS_PER_PHONE = 3
  CONFIRMATION_TEXTS_PER_ACCOUNT = 5
  CONFIRMATION_TEXT_WINDOW = 1.day

  # Past this many S0 reports in an hour from one account, further ones don't
  # ring HQ's phones. Never counted by phone number: it isn't verified, so
  # someone could use up another person's calls.
  EMERGENCY_CALLS_PER_ACCOUNT = 5
  EMERGENCY_CALL_WINDOW = 1.hour

  # Everything that should happen once a new report is on file: the HQ email,
  # the Slack post, the reporter's confirmation text and, for emergencies,
  # the phone calls. Shared by the public form and S0/S1 incident logs.
  def dispatch_notifications!
    IncidentReportMailer.new_report(self).deliver_later
    SendIncidentReportToSlackJob.perform_later(id)
    SendIncidentReportConfirmationSmsJob.perform_later(id) if confirmation_text_due?
    return unless emergency?

    if emergency_calls_used_up?
      comments.create!(body: "HQ's phones weren't rung for this report: the same account filed " \
                             "#{EMERGENCY_CALLS_PER_ACCOUNT} or more other S0 reports in the hour before it.")
    else
      InitiateEmergencyIncidentCallsJob.perform_later(id)
    end
  end

  def emergency_allowed?
    return false if event.blank? # custom / historical events
    return true if event.ends_at.blank?

    event.ends_at >= EMERGENCY_EVENT_WINDOW.ago
  end

  def medical_emergency?
    incident_type == "medical_emergency"
  end

  def emergency?
    priority == IncidentLevel::EMERGENCY
  end

  def priority_code
    IncidentLevel.code(priority)
  end

  # Records that the given caller acknowledged the emergency call. Idempotent
  # per phone number. Adds a timeline comment on first acknowledgement.
  # Returns the full, ordered list of acknowledger names.
  def record_acknowledgement!(name:, phone:)
    acks = acknowledgements.dup
    unless acks.any? { |a| a["phone"] == phone }
      acks << { "name" => name, "phone" => phone, "at" => Time.current.iso8601 }
      update!(acknowledgements: acks)

      comment = comments.create!(
        source: "phone",
        body: "#{name.presence || phone} acknowledged the incident via emergency phone call."
      )
      SendIncidentReportCommentToSlackJob.perform_later(comment.id) if slack_message_ts.present?
    end
    acknowledger_names
  end

  # The other reports HQ's phones were rung about in the same round of calls.
  def reports_rung_together
    return IncidentReport.none if emergency_calls_placed_at.nil?

    IncidentReport.where(emergency_calls_placed_at: emergency_calls_placed_at).where.not(id: id).order(:created_at)
  end

  def acknowledger_names
    acknowledgements.map { |a| a["name"].presence || a["phone"] }
  end

  def role_label
    ROLES[reporter_role]
  end

  def incident_type_label
    INCIDENT_TYPES[incident_type]
  end

  def priority_label
    PRIORITIES[priority]
  end

  private

  def confirmation_text_due?
    recent = IncidentReport.where.not(id: id).where(created_at: CONFIRMATION_TEXT_WINDOW.ago..)
    return false if recent.where(reporter_phone: reporter_phone).count >= CONFIRMATION_TEXTS_PER_PHONE

    user_id.nil? || recent.where(user_id: user_id).count < CONFIRMATION_TEXTS_PER_ACCOUNT
  end

  def emergency_calls_used_up?
    return false if user_id.nil?

    IncidentReport.where.not(id: id)
      .where(user_id: user_id, priority: IncidentLevel::EMERGENCY, created_at: EMERGENCY_CALL_WINDOW.ago..)
      .count >= EMERGENCY_CALLS_PER_ACCOUNT
  end

  def force_emergency_priority_if_services_called
    self.priority = IncidentLevel::EMERGENCY if emergency_services_called? && emergency_allowed?
  end

  def downgrade_emergency_for_old_events
    self.priority = IncidentLevel::EMERGENCY_FALLBACK if priority == IncidentLevel::EMERGENCY && !emergency_allowed?
  end

  def event_or_custom_event_present
    return if event_id.present? || custom_event_name.present?

    errors.add(:base, "Please choose an event")
  end

  def acceptable_attachments
    return unless attachments.attached?

    if attachments.count > MAX_ATTACHMENT_COUNT
      errors.add(:attachments, "can include at most #{MAX_ATTACHMENT_COUNT} files")
    end

    attachments.each do |attachment|
      next unless attachment.byte_size > MAX_ATTACHMENT_BYTE_SIZE

      errors.add(:attachments, "#{attachment.filename} is too large (max 25MB per file)")
    end
  end
end
