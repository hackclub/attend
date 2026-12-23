class Setting < ApplicationRecord
  self.implicit_order_column = "created_at"

  has_paper_trail

  validates :key, presence: true, uniqueness: true

  MAINTENANCE_MODE = "maintenance_mode".freeze
  TWILIO_ENABLED = "twilio_enabled".freeze
  TWILIO_FROM_NUMBER = "twilio_from_number".freeze
  TWILIO_VERIFY_SERVICE_SID = "twilio_verify_service_sid".freeze
  TWILIO_VERIFY_WHATSAPP = "twilio_verify_whatsapp".freeze
  WHATSAPP_ENABLED = "whatsapp_enabled".freeze
  WAIVER_SENDING_PAUSED = "waiver_sending_paused".freeze
  STAFF_PROFILE_REQUIRED = "staff_profile_required".freeze
  INCIDENT_REPORTS_SLACK_CHANNEL_ID = "incident_reports_slack_channel_id".freeze
  INCIDENT_REPORTS_RESPONDER_USER_IDS = "incident_reports_responder_user_ids".freeze
  INCIDENT_REPORTS_CUSTOM_EVENTS = "incident_reports_custom_events".freeze
  INCIDENT_REPORTS_SLACK_WORK_OBJECTS = "incident_reports_slack_work_objects".freeze
  SUPPORT_SMS_NOTIFICATIONS_ENABLED = "support_sms_notifications_enabled".freeze
  SUPPORT_SMS_NOTIFICATION_NUMBERS = "support_sms_notification_numbers".freeze
  SUPPORT_EMAIL_NOTIFICATION_ADDRESSES = "support_email_notification_addresses".freeze
  BROADCAST_REVIEW_RECIPIENT_USER_IDS = "broadcast_review_recipient_user_ids".freeze
  ADMIN_HELP_SLACK_CHANNEL_ID = "admin_help_slack_channel_id".freeze
  ADMIN_HELP_SLACK_LAST_SYNC = "admin_help_slack_last_sync".freeze

  # Slack channel where event admins ask questions about Attend. Only defaulted
  # in production so dev and staging never invite people to the real channel.
  DEFAULT_ADMIN_HELP_SLACK_CHANNEL_ID = "C0C6QQ6M23D".freeze

  ORG_SUPPORT_SLACK_CHANNEL_ID = "org_support_slack_channel_id".freeze
  ORG_SUPPORT_SLACK_LAST_SYNC = "org_support_slack_last_sync".freeze

  # Slack channel (#attend-org-support) holding every kind of admin while
  # their events are on. Production-only default, as above.
  DEFAULT_ORG_SUPPORT_SLACK_CHANNEL_ID = "C0C8FDYLNR3".freeze

  class << self
    def maintenance_mode?
      get(MAINTENANCE_MODE) == "true"
    end

    def maintenance_mode=(enabled)
      set(MAINTENANCE_MODE, enabled.to_s)
    end

    def twilio_enabled?
      get(TWILIO_ENABLED) == "true"
    end

    def twilio_enabled=(enabled)
      set(TWILIO_ENABLED, enabled.to_s)
    end

    def twilio_from_number
      get(TWILIO_FROM_NUMBER)
    end

    def twilio_from_number=(number)
      set(TWILIO_FROM_NUMBER, number.to_s.gsub(/\s/, ""))
    end

    def twilio_verify_service_sid
      get(TWILIO_VERIFY_SERVICE_SID).presence
    end

    def twilio_verify_service_sid=(sid)
      set(TWILIO_VERIFY_SERVICE_SID, sid.to_s.strip)
    end

    # Send verification codes to non-+1 numbers over WhatsApp instead of SMS.
    # Needs a WhatsApp sender attached to the Verify service in Twilio.
    def twilio_verify_whatsapp?
      get(TWILIO_VERIFY_WHATSAPP) == "true"
    end

    def twilio_verify_whatsapp=(enabled)
      set(TWILIO_VERIFY_WHATSAPP, enabled.to_s)
    end

    # Send automated messages to numbers outside +1 as WhatsApp templates,
    # from the same number as SMS (twilio_from_number).
    def whatsapp_enabled?
      get(WHATSAPP_ENABLED) == "true"
    end

    def whatsapp_enabled=(enabled)
      set(WHATSAPP_ENABLED, enabled.to_s)
    end

    def waiver_sending_paused?
      get(WAIVER_SENDING_PAUSED) == "true"
    end

    def waiver_sending_paused=(enabled)
      set(WAIVER_SENDING_PAUSED, enabled.to_s)
    end

    # Whether a complete staff profile (StaffProfile) is needed to use the
    # admin console and to train. Off until staff have been told, so turning
    # it on is a decision and not a side effect of a deploy.
    def staff_profile_required?
      get(STAFF_PROFILE_REQUIRED) == "true"
    end

    def staff_profile_required=(enabled)
      set(STAFF_PROFILE_REQUIRED, enabled.to_s)
    end

    def incident_reports_slack_channel_id
      get(INCIDENT_REPORTS_SLACK_CHANNEL_ID).presence
    end

    def incident_reports_slack_channel_id=(channel_id)
      set(INCIDENT_REPORTS_SLACK_CHANNEL_ID, channel_id.to_s.strip)
    end

    # Whether new reports go to Slack as a Work Object card (details open in
    # Slack's side panel, only for global admins whose Hack Club account is
    # linked to that Slack user) instead of the Block Kit summary. Off until
    # the Slack app has Work Object previews and interactivity switched on.
    def incident_reports_slack_work_objects?
      get(INCIDENT_REPORTS_SLACK_WORK_OBJECTS) == "true"
    end

    def incident_reports_slack_work_objects=(enabled)
      set(INCIDENT_REPORTS_SLACK_WORK_OBJECTS, ActiveModel::Type::Boolean.new.cast(enabled).to_s)
    end

    def incident_reports_responder_user_ids=(ids)
      set(INCIDENT_REPORTS_RESPONDER_USER_IDS, Array(ids).reject(&:blank?).uniq.join(","))
    end

    def incident_reports_responder_user_id_list
      get(INCIDENT_REPORTS_RESPONDER_USER_IDS).to_s.split(",").map(&:strip).reject(&:blank?)
    end

    # The selected responders who can still open the reports they're told
    # about: someone who loses incident report access stops getting the
    # emails, Slack DMs and emergency calls too, without anyone having to
    # edit this list.
    def incident_responders
      ids = incident_reports_responder_user_id_list
      return User.none if ids.empty?

      User.with_incident_reports_access.where(id: ids)
    end

    # Recipient lists derived from responder profiles.
    def incident_reports_notify_email_list
      incident_responders.map(&:email).compact.uniq
    end

    # Only the Slack ID Hack Club Auth vouches for (see User.verified_slack_id_from).
    # The DM carries the reporter's name, email, phone and the summary, so a
    # member ID typed into someone's profile must never decide who receives it.
    # Responders without a linked Slack account get the email only.
    def incident_reports_slack_dm_user_id_list
      incident_responders.pluck(:verified_slack_id).compact_blank.uniq
    end

    def incident_reports_custom_events=(value)
      set(INCIDENT_REPORTS_CUSTOM_EVENTS, value.to_s.strip)
    end

    def incident_reports_custom_events
      get(INCIDENT_REPORTS_CUSTOM_EVENTS).presence
    end

    # Names of past events that never ran on Attend, for the incident form.
    def incident_reports_custom_event_list
      incident_reports_custom_events.to_s.split(/[\n;]+/).map(&:strip).reject(&:blank?).uniq
    end

    # [{ name:, phone: }] for everyone whose profile has a phone number.
    def incident_reports_emergency_phone_list
      incident_responders.filter_map do |user|
        phone = user.phone.to_s.gsub(/[^\d+]/, "")
        next if phone.blank?

        { name: user.display_name_or_fallback, phone: phone }
      end
    end

    def support_sms_notifications_enabled?
      get(SUPPORT_SMS_NOTIFICATIONS_ENABLED) == "true"
    end

    def support_sms_notifications_enabled=(enabled)
      set(SUPPORT_SMS_NOTIFICATIONS_ENABLED, enabled.to_s)
    end

    def support_sms_notification_numbers=(numbers)
      list = Array(numbers).flat_map { |n| n.to_s.split(/[\n,;]+/) }
                           .map { |n| n.gsub(/[^\d+]/, "") }
                           .reject(&:blank?).uniq
      set(SUPPORT_SMS_NOTIFICATION_NUMBERS, list.join(","))
    end

    # E.164 numbers texted when a new inbound support ticket is opened.
    def support_sms_notification_number_list
      get(SUPPORT_SMS_NOTIFICATION_NUMBERS).to_s.split(",").map(&:strip).reject(&:blank?)
    end

    def support_email_notification_addresses=(addresses)
      list = Array(addresses).flat_map { |a| a.to_s.split(/[\s,;]+/) }
                             .map { |a| a.strip.downcase }
                             .reject(&:blank?).uniq
      set(SUPPORT_EMAIL_NOTIFICATION_ADDRESSES, list.join(","))
    end

    # Addresses emailed when a new inbound support ticket is opened. Empty by
    # default, so nobody gets these until a global admin opts them in.
    def support_email_notification_address_list
      get(SUPPORT_EMAIL_NOTIFICATION_ADDRESSES).to_s.split(",").map(&:strip).reject(&:blank?)
    end

    def broadcast_review_recipient_user_ids=(ids)
      set(BROADCAST_REVIEW_RECIPIENT_USER_IDS, Array(ids).reject(&:blank?).uniq.join(","))
    end

    def broadcast_review_recipient_user_id_list
      get(BROADCAST_REVIEW_RECIPIENT_USER_IDS).to_s.split(",").map(&:strip).reject(&:blank?)
    end

    # Global admins picked to get "held for review" emails. Anyone picked who
    # has since stopped being a global admin drops out, since they could no
    # longer open the review. Empty means nobody has been picked.
    def broadcast_review_recipients
      ids = broadcast_review_recipient_user_id_list
      return User.none if ids.empty?

      User.where(id: ids, global_role: "global_admin")
    end

    def admin_help_slack_channel_id
      get(ADMIN_HELP_SLACK_CHANNEL_ID).presence ||
        (Rails.env.production? ? DEFAULT_ADMIN_HELP_SLACK_CHANNEL_ID : nil)
    end

    def admin_help_slack_channel_id=(channel_id)
      set(ADMIN_HELP_SLACK_CHANNEL_ID, channel_id.to_s.strip)
    end

    # Every channel Attend itself posts to or keeps members in, including any
    # that already holds incident reports. An event's participants must never
    # be invited to one of these (Event#slack_channel_for_invites).
    def internal_slack_channel_ids
      [
        admin_help_slack_channel_id, DEFAULT_ADMIN_HELP_SLACK_CHANNEL_ID,
        org_support_slack_channel_id, DEFAULT_ORG_SUPPORT_SLACK_CHANNEL_ID,
        SendIncidentToSlackJob::CONDUCT_CHANNEL_ID,
        SendIncidentReportToSlackJob.channel_id,
        *IncidentReport.where.not(slack_channel_id: nil).distinct.pluck(:slack_channel_id)
      ].compact_blank.map { |id| id.strip.upcase }.uniq
    end

    # Counts from the last full sync, e.g. { "at" => ..., "added" => 3 }.
    def admin_help_slack_last_sync
      JSON.parse(get(ADMIN_HELP_SLACK_LAST_SYNC).presence || "{}")
    rescue JSON::ParserError
      {}
    end

    def admin_help_slack_last_sync=(summary)
      set(ADMIN_HELP_SLACK_LAST_SYNC, summary.to_json)
    end

    def org_support_slack_channel_id
      get(ORG_SUPPORT_SLACK_CHANNEL_ID).presence ||
        (Rails.env.production? ? DEFAULT_ORG_SUPPORT_SLACK_CHANNEL_ID : nil)
    end

    def org_support_slack_channel_id=(channel_id)
      set(ORG_SUPPORT_SLACK_CHANNEL_ID, channel_id.to_s.strip)
    end

    # Counts from the last full sync, e.g. { "at" => ..., "added" => 3, "removed" => 1 }.
    def org_support_slack_last_sync
      JSON.parse(get(ORG_SUPPORT_SLACK_LAST_SYNC).presence || "{}")
    rescue JSON::ParserError
      {}
    end

    def org_support_slack_last_sync=(summary)
      set(ORG_SUPPORT_SLACK_LAST_SYNC, summary.to_json)
    end

    def get(key)
      find_by(key: key)&.value
    end

    def set(key, value)
      setting = find_or_initialize_by(key: key)
      setting.update!(value: value)
      setting
    end
  end
end
