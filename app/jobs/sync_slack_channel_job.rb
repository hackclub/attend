class SyncSlackChannelJob < ApplicationJob
  include SlackChannelSync

  queue_as :default

  # Slack conversations.invite is Tier 3 (~50 req/min) — pause between calls
  # so large events don't trip the rate limit.
  INVITE_PAUSE = 0.1

  # However often the sync is run, each person is asked to connect Slack at
  # most this often.
  REMINDER_INTERVAL = 1.day

  def perform(event_id, send_emails: false)
    event = Event.find(event_id)
    channel_id = event.slack_channel_for_invites
    return if channel_id.blank?

    slack_service = SlackService.new
    completed_participants = event.participant_events.complete
    participants_with_slack = completed_participants
      .joins(:participant)
      .where.not(participants: { slack_user_id: [ nil, "" ] })
    participants_without_slack = completed_participants
      .joins(:participant)
      .where(participants: { slack_user_id: [ nil, "" ] })

    total = participants_with_slack.count
    added_count = 0
    already_member_count = 0
    failed_count = 0
    banned_count = 0
    processed = 0
    channel_members = prefetch_channel_members(slack_service, channel_id) if total > 1

    participants_with_slack.includes(participant: :user).find_each do |pe|
      begin
        # Left for someone to decide one at a time, on the person's own page.
        if pe.participant_banned?
          banned_count += 1
        elsif channel_members&.include?(pe.participant.slack_user_id)
          already_member_count += 1
        else
          result = throttle_slack(INVITE_PAUSE) do
            slack_service.invite_to_channel(channel_id: channel_id, user_id: pe.participant.slack_user_id)
          end
          result[:already_member] ? already_member_count += 1 : added_count += 1
        end
      rescue SlackService::Error => e
        Rails.logger.error("[SyncSlackChannel] Failed to add #{pe.participant.slack_user_id}: #{e.message}")
        failed_count += 1
      end

      processed += 1
      if (processed % 10).zero? || processed == total
        broadcast(event, status: "running", total: total, processed: processed,
                  added: added_count, already_member: already_member_count, failed: failed_count)
      end
    end

    emailed_count = 0
    if send_emails
      participants_without_slack.includes(participant: :user).find_each do |pe|
        next if pe.participant_banned? || !reminder_due?(pe)

        ParticipantMailer.slack_link_reminder(participant_event: pe).deliver_later
        emailed_count += 1
      end
    end

    event.update!(last_slack_sync_at: Time.current)

    broadcast(event, status: "completed", total: total, processed: processed,
              added: added_count, already_member: already_member_count,
              failed: failed_count, banned: banned_count, emailed: emailed_count)
  end

  private

  # Claims the person's reminder for the interval, so two syncs started
  # together can't both send it.
  def reminder_due?(participant_event)
    Rails.cache.write("slack_link_reminder/#{participant_event.id}", true,
      unless_exist: true, expires_in: REMINDER_INTERVAL)
  end

  def broadcast(event, payload)
    ActionCable.server.broadcast("slack_sync_#{event.id}", payload)
  rescue => e
    Rails.logger.error("[SyncSlackChannelJob] Failed to broadcast: #{e.message}")
  end
end
