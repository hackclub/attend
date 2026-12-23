module Admin
  module AuditLogsHelper
    # A DocuSeal submitter slug is a bearer credential: it is the whole signing
    # link (Docuseal.signing_url), so it is redacted like a token.
    SENSITIVE_FIELD_PATTERNS = /password|token|secret|api_key|otp|access_key|docuseal_\w*_slug/i

    # Columns holding an exact date of birth, a home or travel pickup address,
    # or a phone number, on participants, guardians, emergency contacts and
    # travel alike. PII-restricted
    # roles (see EventRoleAssignment::PII_RESTRICTED_ROLES) can reach a
    # participant's change history, and a changeset is just as revealing as the
    # field itself. Read from the SensitiveFields registry, by name across the
    # models whose versions the history page shows.
    HISTORY_MODELS = %w[Participant Guardian GuardianParticipantEvent EmergencyContact Travel User].freeze

    PII_FIELDS = SensitiveFields.names(models: HISTORY_MODELS, kinds: %i[birth_date address phone]).freeze

    # The history page mixes in Guardian and EmergencyContact versions. A
    # participant's own email address is visible to PII-restricted roles; the
    # people around them still aren't.
    EMAIL_FIELDS = SensitiveFields.names(models: HISTORY_MODELS, kinds: :email).freeze

    def audit_field_label(field)
      field.to_s.humanize
    end

    def audit_changed_field_pairs(changed_fields)
      return [] if changed_fields.blank?

      changed_fields.map do |field, change|
        if change.is_a?(Array) && change.length == 2
          [ field, change[0], change[1] ]
        else
          [ field, nil, change ]
        end
      end
    end

    # Returns a hash of {field => [old, new]} from a PaperTrail::Version.
    # Hides framework noise so the diff stays human-readable. Pass
    # `hide_pii: true` to also drop dates of birth, addresses, phone numbers,
    # links to signed documents, and everyone-but-the-participant's email, and `hide_full_medical: true`
    # to stop medical changes at what the trimmed medical view shows.
    def audit_version_changes(version, hide_pii: false, hide_full_medical: false)
      raw = (version.respond_to?(:changeset) ? version.changeset : nil) || {}
      cleaned = raw.except("updated_at", "created_at", "encrypted_password", "remember_created_at",
        "current_sign_in_at", "last_sign_in_at", "current_sign_in_ip", "last_sign_in_ip",
        "sign_in_count", "oidc_claims")
      cleaned = cleaned.except(*MedicalPolicy::FULL_DETAIL_FIELDS[version.item_type]) if hide_full_medical
      return cleaned unless hide_pii

      hidden = PII_FIELDS | SensitiveFields.restricted_names(version.item_type)
      hidden += EMAIL_FIELDS unless version.item_type == "Participant"
      cleaned.except(*hidden)
    rescue => e
      Rails.logger.warn("[AuditLog] Could not parse version #{version.id}: #{e.message}")
      {}
    end

    def audit_user_label(whodunnit, users_by_id = {})
      return "System" if whodunnit.blank?

      user = users_by_id[whodunnit] || User.find_by(id: whodunnit)
      user&.display_name_or_fallback || "User ##{whodunnit}"
    end

    def audit_format_value(field, value)
      return content_tag(:span, "—", class: "text-gray-400 italic") if value.nil? || value == ""

      if SENSITIVE_FIELD_PATTERNS.match?(field.to_s)
        return content_tag(:span, "[redacted]", class: "text-gray-400 italic")
      end

      formatted = case value
      when true then "yes"
      when false then "no"
      when Hash, Array then JSON.pretty_generate(value)
      when Time, DateTime, ActiveSupport::TimeWithZone
        # The console shows raw values as ISO 8601, per Cloudscape's timestamp pattern.
        console_ui? ? value.iso8601 : value.strftime("%Y-%m-%d %H:%M:%S %Z")
      when Date then value.strftime("%Y-%m-%d")
      else value.to_s
      end

      content_tag(:span, formatted, class: "whitespace-pre-wrap break-words")
    end
  end
end
