# Text a person typed about someone, in records a tool reads or changes. It can
# name anyone or give an address, so an anonymized connection doesn't get it,
# and the audit log says that it changed but not what it said.
module TypedText
  extend ActiveSupport::Concern

  private

  # Replaces the model's typed text in a tool's response on an anonymized
  # connection. Short clinical values (allergies, medications) aren't in the
  # list: they are what anonymized medical access is for, and
  # Mcp::ResponseFilter still takes emails and phone numbers out of them.
  def without_typed_text(model, attributes)
    return attributes unless anonymized?

    hidden = SensitiveFields.typed_text_names(model)
    attributes.to_h { |name, value| [ name, hidden.include?(name.to_s) ? typed_text(value) : value ] }
  end

  # Rendered variants of typed text (HTML, channel previews) need the same
  # treatment as their source columns, even though their response keys differ.
  def typed_text(value)
    anonymized? && value.present? ? Mcp::ResponseFilter::REDACTED : value
  end

  # Saves a record and logs what changed, in one transaction. Keep the record out of
  # instance variables, or audit_write! logs it a second time with the typed
  # text in it.
  def save_audited!(record)
    record.class.transaction do
      record.save!
      changed = record.previous_changes.except("created_at", "updated_at")
      log_change!(record, changed) if changed.any?
    end
  end

  def log_change!(record, changed, action: :record_update, metadata: {})
    hidden = SensitiveFields.typed_text_names(record.class)
    redacted = AuditLog.redact_sensitive_fields(record, changed)
      .to_h { |name, change| [ name, hidden.include?(name.to_s) ? SensitiveFields::REDACTED : change ] }

    AuditLog.log!(action: action, record: record, actor: current_user, event: Current.event, changed_fields: redacted,
      metadata: mcp_audit_metadata.merge(metadata))
  end
end
