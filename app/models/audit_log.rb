class AuditLog < ApplicationRecord
  self.implicit_order_column = "created_at"

  belongs_to :actor, class_name: "User", foreign_key: "actor_user_id", optional: true
  belongs_to :event, optional: true
  belongs_to :record, polymorphic: true, optional: true

  enum :action, {
    record_create: "create",
    record_update: "update",
    record_destroy: "destroy",
    export: "export",
    api_call: "api_call",
    login: "login",
    view: "view",
    send_invite: "send_invite",
    slack_blast: "slack_blast",
    impersonate: "impersonate",
    sign_out_everywhere: "sign_out_everywhere",
    update_integrations: "update_integrations",
    update_travel: "update_travel",
    resend_invitation: "resend_invitation",
    resend_guardian_invite: "resend_guardian_invite",
    replace_guardian: "replace_guardian",
    guardian_portal_link: "guardian_portal_link",
    clear_email_bounce: "clear_email_bounce",
    clear_guardian_email_bounce: "clear_guardian_email_bounce",
    event_select: "select",
    reset_waiver: "reset_waiver",
    reset_freedom_waiver: "reset_freedom_waiver",
    approve_registration_change_request: "approve",
    request_follow_up: "request_follow_up",
    dismiss_registration_change_request: "dismiss",
    send_travel_update_reminder: "send_travel_update_reminder",
    approve_um: "approve_um",
    reject_um: "reject_um",
    um_proof: "um_proof",
    withdraw: "withdraw",
    unwithdraw: "unwithdraw",
    resend_waiver_completion_email: "resend_waiver_completion_email",
    share_event_resource: "share",
    unshare_event_resource: "unshare",
    resend_custom_document: "resend_custom_document",
    reset_custom_document: "reset_custom_document",
    update_medical: "update_medical",
    undo_check_in: "undo_check_in",
    update_safeguarding: "update_safeguarding",
    invite_to_slack_channel: "invite_to_slack_channel",
    merge_duplicate: "merge_duplicate",
    update_accommodation: "update_accommodation",
    nfc_badge_assigned: "nfc_badge_assigned",
    nfc_badge_reset: "nfc_badge_reset",
    confirm_nfc_badge: "confirm_nfc_badge",
    reset_nfc_badge: "reset_nfc_badge",
    passport_pair: "passport_pair",
    passport_revoke: "passport_revoke",
    id_check: "id_check",
    regenerate_api_key: "regenerate_api_key",
    clear_waiver_dates_warning: "clear_waiver_dates_warning",
    attach_image: "attach_image",
    update_groups: "update_groups",
    use_default_docuseal_template: "use_default",
    sync_docuseal_template: "sync",
    save_docuseal_template: "save",
    update_docuseal_mappings: "update_mappings",
    refresh_flight_leg: "refresh_flight_leg",
    update_setup_schedule: "update_schedule",
    update_setup_modules: "update_modules",
    update_setup_waivers: "update_waivers",
    add_team_member: "add_team_member",
    remove_team_member: "remove_team_member",
    complete_setup: "complete",
    sync_slack_channel: "sync_slack_channel",
    ticket_close: "close",
    ticket_reopen: "reopen",
    ticket_assign: "assign",
    ticket_set_event: "set_event",
    ticket_set_subject: "set_subject",
    ticket_merge: "merge",
    toggle_support_sms: "toggle_support_sms",
    update_support_sms_numbers: "update_support_sms_numbers",
    update_support_email_addresses: "update_support_email_addresses",
    trigger_airtable_sync: "trigger_airtable_sync",
    create_vote_event: "create_vote_event",
    dismiss_pickup: "dismiss_pickup",
    restore_pickup: "restore_pickup",
    refresh_all: "refresh_all",
    revoke: "revoke",
    reinstate: "reinstate",
    move: "move",
    rotate_api_token: "rotate",
    reorder_groups: "reorder",
    unassign: "unassign",
    cancel: "cancel",
    confirm: "confirm",
    send_to_slack: "send_to_slack",
    escalate: "escalate",
    escalate_to_fire_department: "escalate_to_fire_department",
    send_now: "send_now",
    approve_broadcast: "approve_broadcast",
    reject_broadcast: "reject_broadcast",
    update_review_recipients: "update_review_recipients",
    retry_delivery: "retry_delivery",
    retry_failed: "retry_failed",
    send_to_new_recipients: "send_to_new_recipients",
    upload_image: "upload_image",
    retry_recipient: "retry_recipient",
    link_guardian: "link_guardian",
    refresh_flight_tracking: "refresh_flight_tracking",
    resync_airtable: "resync_airtable",
    connect_airtable: "connect_airtable",
    disconnect_airtable: "disconnect_airtable",
    revoke_invite: "revoke_invite",
    resend_event_creation_invite: "resend",
    accept_event_creation_invite: "accept",
    send_held_invitations: "send_held_invitations",
    destroy_avatar: "destroy_avatar",
    toggle_maintenance: "toggle_maintenance",
    add_check_in_point: "add_check_in_point",
    toggle_twilio: "toggle_twilio",
    toggle_waiver_sending: "toggle_waiver_sending",
    toggle_staff_profile_required: "toggle_staff_profile_required",
    update_twilio_from_number: "update_twilio_from_number",
    update_twilio_verify: "update_twilio_verify",
    toggle_whatsapp: "toggle_whatsapp",
    update_admin_help_slack_channel: "update_admin_help_slack_channel",
    sync_admin_help_slack_channel: "sync_admin_help_slack_channel",
    update_org_support_slack_channel: "update_org_support_slack_channel",
    sync_org_support_slack_channel: "sync_org_support_slack_channel",
    approve_visa_letter: "approve_letter",
    reject_visa_letter: "reject_letter",
    downgrade_visa_letter_rejection: "downgrade_rejection",
    resend_visa_letter: "resend_letter",
    invalidate_visa_letter: "invalidate_letter",
    # Check-in readers (Reader). Renames and setting changes are "update".
    pair_reader: "pair_reader",
    unpair_reader: "unpair_reader",
    take_over_reader: "take_over",
    # No longer recorded: the visa outcome went. Kept so earlier entries read.
    record_visa_outcome: "record_visa_outcome"
  }

  validates :record_type, presence: true
  validates :record_id, presence: true
  validates :action, presence: true

  scope :for_record, ->(record) { where(record_type: record.class.name, record_id: record.id) }
  scope :by_actor, ->(user) { where(actor_user_id: user.id) }
  scope :recent, -> { order(created_at: :desc).limit(100) }

  # What may not sit readable in audit_logs.changed_fields: the values of
  # `encrypts`-declared attributes (plaintext in previous_changes, encrypted
  # at rest everywhere else) and the PII columns in the SensitiveFields
  # registry (dates of birth, addresses, phone numbers, email addresses). The
  # field name is kept, so a row still says what changed. Every audit writer
  # (admin, MCP, API, operations) goes through this. Rows written before the
  # registry existed are left as they were.
  def self.redact_sensitive_fields(record, changed_fields)
    SensitiveFields.redact_changes(record, changed_fields)
  end

  def self.log!(action:, record:, actor: nil, event: nil, changed_fields: {}, metadata: {})
    create!(
      action: action,
      record: record,
      actor: actor,
      event: event,
      changed_fields: changed_fields,
      metadata: metadata
    )
  end

  # A "view" entry for a GET, written by a job so the request doesn't write.
  # The enqueue is still part of the request: if it fails, so does the page,
  # and the entry carries the time of the view, not of the job. The job
  # retries until the entry is written (see AuditViewJob).
  def self.log_view_later(record:, actor:, event: nil, metadata: {})
    AuditViewJob.perform_later(
      record_type: record.class.polymorphic_name,
      record_id: record.id,
      actor_user_id: actor&.id,
      event_id: event&.id,
      metadata: metadata.deep_stringify_keys,
      viewed_at: Time.current
    )
  end

  def readonly?
    persisted?
  end
end
