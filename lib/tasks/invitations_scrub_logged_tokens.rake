namespace :invitations do
  # PaperTrail versions and audit logs used to copy invitation links' tokens in
  # plaintext. The models and SensitiveFields::LINK_TOKENS keep them out now;
  # this clears the copies already made. Run it once that deploy has fully
  # rolled out: old pods still write them until then. The links keep working.
  #
  #   rails invitations:scrub_logged_tokens           # dry run, counts only
  #   APPLY=1 rails invitations:scrub_logged_tokens   # write
  desc "Remove invitation link tokens from versions and audit logs (dry run unless APPLY=1)"
  task scrub_logged_tokens: :environment do
    apply = ENV["APPLY"] == "1"
    types = SensitiveFields::LINK_TOKENS.keys
    counts = Hash.new(0)

    # Raises on a row it can't read: that needs looking at, not passing over.
    without_token = ->(text) do
      loaded = text.presence && PaperTrail.serializer.load(text)
      loaded&.key?("token") ? PaperTrail.serializer.dump(loaded.except("token")) : text
    end

    PaperTrail::Version.where(item_type: types).find_each do |version|
      object = without_token.call(version.object)
      object_changes = without_token.call(version.object_changes)
      next if object == version.object && object_changes == version.object_changes

      counts[:versions] += 1
      version.update_columns(object: object, object_changes: object_changes) if apply
    end

    AuditLog.where(record_type: types).where("changed_fields ? 'token'").find_each do |log|
      next if log.changed_fields["token"] == SensitiveFields::REDACTED

      counts[:audit_logs] += 1
      # AuditLog is read-only once written; taking a leaked secret out is worth
      # going around that for.
      AuditLog.where(id: log.id).update_all(changed_fields: log.changed_fields.merge("token" => SensitiveFields::REDACTED)) if apply
    end

    puts "Versions holding a token: #{counts[:versions]}"
    puts "Audit logs holding a token: #{counts[:audit_logs]}"
    puts apply ? "Scrubbed." : "Dry run: re-run with APPLY=1 to write changes."
  end
end
