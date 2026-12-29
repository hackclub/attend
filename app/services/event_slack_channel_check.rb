# Whether someone may point an event at a Slack channel. Attend's bot adds the
# event's participants to it, so the channel has to be one the person choosing
# it is already in, going by the Slack account Hack Club Auth vouches for.
# Global admins may pick any channel Event itself accepts.
class EventSlackChannelCheck
  def initialize(event, user)
    @event = event
    @user = user
  end

  # What's wrong, worded to follow "Channel ID", or nil when it's fine.
  def problem
    return if @event.slack_channel_id.blank? || @user.global_admin?

    if used_by_someone_elses_event?
      "is already used by another event"
    elsif @user.verified_slack_id.blank?
      "can only be set once your Hack Club account is linked to Slack. Link it at auth.hackclub.com and sign in again, or ask a global admin to set it"
    elsif !SlackService.new.channel_member_ids(channel_id: @event.slack_channel_id).include?(@user.verified_slack_id)
      "is a channel you're not in. Join it in Slack first, then save again"
    end
  rescue SlackService::Error => e
    Rails.logger.warn("[EventSlackChannelCheck] Couldn't list #{@event.slack_channel_id} members: #{e.message}")
    "couldn't be checked with Slack. Add the Hack Club Attend bot to the channel and save again, or ask a global admin to set it"
  end

  private

  def used_by_someone_elses_event?
    Event.where(slack_channel_id: @event.slack_channel_id).where.not(id: @event.id).any? { |other| !@user.ops_for?(other) }
  end
end
