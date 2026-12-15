class SlackService
  SLACK_API_BASE = "https://slack.com/api"

  class Error < StandardError; end

  # Slack refused the call for going over the method's rate limit; wait
  # retry_after seconds before trying again.
  class RateLimited < Error
    attr_reader :retry_after

    def initialize(retry_after)
      @retry_after = retry_after
      super("Slack API rate limited (retry after #{retry_after}s)")
    end
  end

  # The account belongs to the Enterprise org but not to the workspace the
  # channel is in, so it can't be invited until someone adds it there.
  class NotInWorkspace < Error; end

  # The call never reached Slack, or came back unreadable: a timeout, a reset
  # connection, a proxy error page. Nothing to fix by hand, so callers that
  # can retry should, rather than treating it like a refusal from Slack.
  class TransportError < Error; end

  MEMBERS_PAGE_SIZE = 1000

  def initialize(bot_token: nil)
    @bot_token = bot_token || Rails.application.credentials.dig(:slack, :bot_token)
  end

  def invite_to_channel(channel_id:, user_id:)
    response = post("conversations.invite", channel: channel_id, users: user_id)

    if response["ok"]
      { success: true }
    elsif response["error"] == "already_in_channel"
      { success: true, already_member: true }
    elsif response["error"] == "org_user_not_in_team"
      raise NotInWorkspace, "Failed to invite user to channel: #{response["error"]}"
    else
      raise Error, "Failed to invite user to channel: #{response["error"]}"
    end
  end

  # Needs the bot in the channel and the channels:manage (public) or
  # groups:write (private) scope. Slack also answers not_in_channel when the
  # bot itself isn't in the channel, so callers can't take not_member as proof
  # the user is gone unless they know the bot is there.
  def remove_from_channel(channel_id:, user_id:)
    response = post("conversations.kick", channel: channel_id, user: user_id)

    if response["ok"]
      { success: true }
    elsif response["error"] == "not_in_channel"
      { success: true, not_member: true }
    else
      raise Error, "Failed to remove user from channel: #{response["error"]}"
    end
  end

  # Every Slack user ID in the channel, so a sync can skip the people already
  # there instead of spending a rate-limited conversations.invite on each.
  # conversations.members is Tier 4 and pages up to 1,000 IDs per call. Needs
  # channels:read (public) or groups:read (private, with the bot in it);
  # raises Error when Slack refuses, so callers can fall back to inviting
  # everyone.
  def channel_member_ids(channel_id:)
    ids = Set.new
    cursor = nil
    loop do
      params = { channel: channel_id, limit: MEMBERS_PAGE_SIZE }
      params[:cursor] = cursor if cursor.present?
      response = post_form("conversations.members", params)
      raise Error, "Failed to list channel members: #{response["error"]}" unless response["ok"]

      ids.merge(response["members"] || [])
      cursor = response.dig("response_metadata", "next_cursor")
      break if cursor.blank?
    end
    ids
  end

  def get_user_info(user_id:)
    response = post("users.info", user: user_id)

    if response["ok"]
      response["user"]
    else
      raise Error, "Failed to get user info: #{response["error"]}"
    end
  end

  def send_dm(user_id:, text:)
    conversation = open_conversation(user_id: user_id)
    channel_id = conversation["channel"]["id"]

    response = post("chat.postMessage", channel: channel_id, text: text)

    if response["ok"]
      { success: true, ts: response["ts"] }
    else
      raise Error, "Failed to send DM: #{response["error"]}"
    end
  end

  def send_dm_with_blocks(user_id:, text:, blocks: nil, metadata: nil)
    conversation = open_conversation(user_id: user_id)
    channel_id = conversation["channel"]["id"]

    params = { channel: channel_id, text: text }
    params[:blocks] = blocks if blocks
    params[:metadata] = metadata if metadata
    response = post("chat.postMessage", params)

    if response["ok"]
      { success: true, ts: response["ts"] }
    else
      raise Error, "Failed to send DM: #{response["error"]}"
    end
  end

  # metadata carries Work Object entities ({ entities: [...] }) alongside, or
  # instead of, blocks.
  def send_to_channel(channel_id:, text:, blocks: nil, thread_ts: nil, metadata: nil)
    params = { channel: channel_id, text: text }
    params[:blocks] = blocks if blocks
    params[:thread_ts] = thread_ts if thread_ts
    params[:metadata] = metadata if metadata

    response = post("chat.postMessage", params)

    if response["ok"]
      { success: true, ts: response["ts"] }
    else
      raise Error, "Failed to send message to channel: #{response["error"]}"
    end
  end

  def update_channel_message(channel_id:, ts:, text:, blocks: nil, metadata: nil)
    params = { channel: channel_id, ts: ts, text: text }
    params[:blocks] = blocks if blocks
    params[:metadata] = metadata if metadata

    response = post("chat.update", params)

    if response["ok"]
      { success: true, ts: response["ts"] }
    else
      raise Error, "Failed to update message: #{response["error"]}"
    end
  end

  # Work Object side panel (flexpane). Slack asks per viewer, so this is the
  # one place details may go that the channel card must never carry. Pass
  # metadata to show the entity, user_auth_required + user_auth_url to ask the
  # viewer to sign in first, or error ({ status: "restricted" }, ...) to refuse.
  # Answered while Slack waits on the request, so it gets a short timeout.
  def present_entity_details(trigger_id:, metadata: nil, user_auth_required: false, user_auth_url: nil, error: nil)
    params = { trigger_id: trigger_id }
    params[:metadata] = metadata if metadata
    params[:user_auth_required] = true if user_auth_required
    params[:user_auth_url] = user_auth_url if user_auth_url
    params[:error] = error if error

    checked_entity_call("entity.presentDetails", params)
  end

  # The comments tab of a Work Object side panel, for one viewer.
  def present_entity_comments(trigger_id:, comments: [], can_post_comment: false, cursor: nil,
                              user_auth_required: false, user_auth_url: nil)
    params = { trigger_id: trigger_id, comments: comments, can_post_comment: can_post_comment }
    params[:cursor] = cursor if cursor
    params[:user_auth_required] = true if user_auth_required
    params[:user_auth_url] = user_auth_url if user_auth_url

    checked_entity_call("entity.presentComments", params)
  end

  # Confirms a comment posted from a Work Object side panel: the saved comment
  # on success, or an error message the viewer sees instead.
  def acknowledge_comment_action(trigger_id:, comment: nil, error: nil)
    params = { trigger_id: trigger_id }
    params[:comment] = comment if comment
    params[:error] = error if error

    checked_entity_call("entity.acknowledgeCommentAction", params)
  end

  def open_conversation(user_id:)
    response = post("conversations.open", users: user_id)

    if response["ok"]
      response
    else
      raise Error, "Failed to open conversation: #{response["error"]}"
    end
  end

  def exchange_code_for_token(code:, redirect_uri:)
    client_id = Rails.application.credentials.dig(:slack, :client_id)
    client_secret = Rails.application.credentials.dig(:slack, :client_secret)

    response = Faraday.post("#{SLACK_API_BASE}/oauth.v2.access") do |req|
      req.headers["Content-Type"] = "application/x-www-form-urlencoded"
      req.body = URI.encode_www_form(
        client_id: client_id,
        client_secret: client_secret,
        code: code,
        redirect_uri: redirect_uri
      )
    end

    parsed = JSON.parse(response.body)

    if parsed["ok"]
      {
        slack_user_id: parsed.dig("authed_user", "id"),
        team_id: parsed["team"]["id"],
        team_name: parsed["team"]["name"]
      }
    else
      raise Error, "Failed to exchange code for token: #{parsed["error"]}"
    end
  rescue Faraday::Error, JSON::ParserError => e
    raise Error, "Slack API error: #{e.message}"
  end

  def authorization_url(participant_event_id:, redirect_uri:)
    client_id = Rails.application.credentials.dig(:slack, :client_id)
    state = generate_state(participant_event_id)

    params = {
      client_id: client_id,
      scope: "",
      user_scope: "identity.basic",
      redirect_uri: redirect_uri,
      state: state
    }

    "https://slack.com/oauth/v2/authorize?#{params.to_query}"
  end

  def generate_state(participant_event_id)
    payload = { participant_event_id: participant_event_id, exp: 1.hour.from_now.to_i }
    JWT.encode(payload, Rails.application.secret_key_base, "HS256")
  end

  def decode_state(state)
    payload = JWT.decode(state, Rails.application.secret_key_base, true, algorithm: "HS256")
    data = payload.first

    if data["exp"] < Time.current.to_i
      raise Error, "State token expired"
    end

    data["participant_event_id"]
  rescue JWT::DecodeError => e
    raise Error, "Invalid state token: #{e.message}"
  end

  private

  def post(method, params = {})
    call_slack(method, "application/json", params.to_json)
  end

  # Slack waits on the HTTP request that triggered these (a click in the side
  # panel), so a slow call must fail fast rather than hold a Puma thread.
  ENTITY_CALL_TIMEOUT = 2

  def checked_entity_call(method, params)
    response = call_slack(method, "application/json", params.to_json, timeout: ENTITY_CALL_TIMEOUT)
    raise Error, "#{method} failed: #{response["error"]}" unless response["ok"]

    response
  end

  # Slack's read methods (conversations.members and friends) ignore JSON
  # bodies, so those go form-encoded.
  def post_form(method, params)
    call_slack(method, "application/x-www-form-urlencoded", URI.encode_www_form(params))
  end

  def call_slack(method, content_type, body, timeout: nil)
    response = Faraday.post("#{SLACK_API_BASE}/#{method}") do |req|
      req.headers["Authorization"] = "Bearer #{@bot_token}"
      req.headers["Content-Type"] = content_type
      req.options.timeout = timeout if timeout
      req.body = body
    end

    raise RateLimited.new(retry_after(response)) if response.status == 429

    parsed = JSON.parse(response.body)
    raise RateLimited.new(retry_after(response)) if parsed["error"] == "ratelimited"

    parsed
  rescue Faraday::Error, JSON::ParserError => e
    raise TransportError, "Slack API error: #{e.message}"
  end

  def retry_after(response)
    response.headers["Retry-After"].to_i.clamp(1, 60)
  end
end
