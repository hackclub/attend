namespace :former_staff do
  desc <<~DESC
    Find access left behind by people removed from an event's staff or a series,
    or given a lesser role on an event, before that took it away.

      1. Active event and series API keys whose issuer could no longer issue
         them. Revoked with APPLY=1; whatever uses the key stops working, so
         give it a new key first.
      2. event_admin roles on a series' events held by someone who was removed
         from that series. Only listed: some were given on purpose, so remove
         the rest from each event's staff page.

    Keys whose issuer's account is gone are left alone.

    ENV:
      APPLY=1   revoke the keys in 1 (default: dry run)
  DESC
  task access: :environment do
    apply = ENV["APPLY"] == "1"

    event_keys = EventApiToken.active.where.not(user_id: nil).includes(:event, :user)
      .reject { |token| token.user.event_admin_for?(token.event) }
    series_keys = SeriesApiToken.active.where.not(user_id: nil).includes(:event_series, :user)
      .reject { |token| token.user.series_owner_for?(token.event_series) }

    puts "#{event_keys.size + series_keys.size} active API keys issued by someone who could no longer issue them (apply=#{apply}):"
    event_keys.each { |token| puts "  - event #{token.event.slug}: #{token.name}, last used #{token.last_used_at&.to_date || 'never'}" }
    series_keys.each { |token| puts "  - series #{token.event_series.slug}: #{token.name}, last used #{token.last_used_at&.to_date || 'never'}" }
    (event_keys + series_keys).each(&:revoke!) if apply

    removed = PaperTrail::Version.where(item_type: "SeriesRoleAssignment", event: "destroy")
      .filter_map(&:reify).map { |role| [ role.user_id, role.event_series_id ] }.uniq
    leftovers = removed.flat_map do |user_id, series_id|
      next [] if SeriesRoleAssignment.exists?(user_id: user_id, event_series_id: series_id)

      EventRoleAssignment.event_admin.includes(:user, :event)
        .where(user_id: user_id, event: Event.where(event_series_id: series_id)).to_a
    end

    puts "#{leftovers.size} event admin roles held by former series members (never changed here):"
    leftovers.each { |role| puts "  - event #{role.event.slug}: #{role.user.email}, added #{role.created_at.to_date}" }

    puts "Dry run: set APPLY=1 to revoke the keys." unless apply
  end
end
