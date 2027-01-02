class MessagesToolbox < ApplicationToolbox
  include TypedText

  AUDIENCES = Message::AUDIENCES.keys.map(&:to_s).freeze
  CHANNELS = Message::CHANNELS.keys.map(&:to_s).freeze
  COMPOSITION_FIELDS = %w[audience audience_filters body channels scheduled_at screened_digest status subject].freeze

  tool "List an event's messages and blasts, newest first.", access: :read, scope: "messages:read" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
    param :status, :string, "Filter by status", enum: Message.statuses.keys, optional: true
    param :limit, :integer, "Page size (default 30, max 100)", optional: true, default: 30
    param :offset, :integer, "Offset from the previous page's next_offset", optional: true
  end
  def index
    require_event!
    authorize! current_event, :show?
    scope = current_event.messages.recent
    scope = scope.where(status: params[:status]) if params[:status].present?
    messages, paging = paginate(scope, max: 100)
    render json: { event: current_event.name, url: event_messages_url(current_event), messages: messages.map { |m| serialize_message(m) }, **paging }
  end

  tool "Show a message with delivery counts and up to 100 failed deliveries.", access: :read, scope: "messages:read" do
    param :message_id, :string, "Message ID"
    param :limit, :integer, "Failed delivery page size (default 20, max 100)", optional: true, default: 20
    param :offset, :integer, "Offset from failed_delivery_paging.next_offset", optional: true
  end
  def show
    load_message!(:show?)
    result = serialize_message(@message, full: true)
    if view_recipients?
      deliveries, paging = paginate(@message.message_deliveries.failed.order(:created_at)
        .includes(:guardian, participant_event: { participant: :user }), max: 100)
      result.merge!(failed_deliveries: deliveries.map { |delivery| serialize_failure(delivery) }, failed_delivery_paging: paging)
    end
    render json: result
  end

  tool "List message composer audiences, channels, and groups. Use participant_events_index to find individual registrations.",
    access: :read, scope: "messages:read" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
  end
  def options
    require_event!
    authorize! current_event, :update?
    groups = current_event.groups_enabled? ? current_event.groups.ordered : Group.none
    audiences = Message::AUDIENCES.reject { |key, _| key == :attendees_in_groups && !current_event.groups_enabled? }
    sms_enabled = Setting.twilio_enabled?
    render json: {
      audiences: audiences.map { |key, label| { value: key.to_s, label: label } },
      channels: Message::CHANNELS.map do |key, label|
        disabled = key == :sms && !sms_enabled
        description = "Attendees only" if key == :slack
        description = "Disabled in settings" if disabled
        { value: key.to_s, label: label, disabled: disabled, description: description }
      end,
      groups: groups.map { |g| { id: g.id, name: g.name, color: g.normalized_color } },
      defaults: { audience: "confirmed_attendees", channels: [ "slack" ] },
      url: event_messages_url(current_event)
    }
  end

  tool "Create a draft. Setting scheduled_at screens and schedules delivery on the selected channels. Use messages_send to send an unscheduled draft.",
    access: :write, scope: "messages:write" do
    param :event_id, :string, "Event ID", optional: true
    param :event_slug, :string, "Event slug", optional: true
    param :audience, :string, "Who to send to", enum: AUDIENCES
    param :channels, [ :string ], "Delivery channels", enum: CHANNELS
    param :body, :string, "Message body", optional: true
    param :subject, :string, "Subject (used for email)", optional: true
    param :participant_event_ids, [ :string ], "Specific registrations (when audience is specific_participants)", optional: true
    param :group_ids, [ :string ], "Group IDs to restrict the audience", optional: true
    param :scheduled_at, :string, "Schedule for later (ISO8601, using event time zone if no offset)", optional: true
  end
  def create
    require_event!
    authorize! current_event, :update?
    @message = current_event.messages.new(sent_by_user: current_user, status: :draft, body: "")
    schedule, flagged = prepare_composition!
    Message.transaction { save_composition!(:record_create, schedule, flagged) }
    render json: serialize_message(@message, full: true)
    suggests :messages_send, "Send this draft once you've reviewed it" if @message.draft?
  end

  tool "Edit a draft or scheduled message. A scheduled message is screened again before delivery on the selected channels.",
    access: :write, scope: "messages:write" do
    param :message_id, :string, "Message ID"
    param :audience, :string, "Who to send to", enum: AUDIENCES, optional: true
    param :channels, [ :string ], "Delivery channels", enum: CHANNELS, optional: true
    param :body, :string, "Message body", optional: true
    param :subject, :string, "Subject (used for email)", optional: true
    param :participant_event_ids, [ :string ], "Specific registrations (when audience is specific_participants)", optional: true
    param :group_ids, [ :string ], "Group IDs to restrict the audience", optional: true
    param :scheduled_at, :string, "Schedule for later (ISO8601, using event time zone if no offset). Pass an empty string to clear the schedule.", optional: true
  end
  def update
    load_message!
    halt error: "Cannot edit a message that has already been sent." unless editable?

    original = @message.attributes.slice(*COMPOSITION_FIELDS)
    schedule, flagged = prepare_composition!
    Message.transaction do
      locked = Message.lock.find(@message.id)
      unless locked.attributes.slice(*COMPOSITION_FIELDS) == original
        halt error: "This message changed while it was being edited. Refresh it and try again."
      end

      save_composition!(:record_update, schedule, flagged)
    end
    render json: serialize_message(@message, full: true)
  end

  tool "Preview a draft or scheduled message, its audience and how it renders on each channel.", access: :read, scope: "messages:read" do
    param :message_id, :string, "Message ID"
  end
  def preview
    load_message!
    halt error: "Cannot preview a message that has already been sent." unless editable?

    recipients = @message.preview_recipients(limit: 20).load
    person = @message.person_for(recipients.first) unless anonymized?
    sms_text = @message.body_as_plain(recipient: person)
    channels = @message.channels
    render json: {
      preview: {
        total_count: @message.recipient_count_estimate,
        recipient_names: recipients.map { |recipient| recipient_name(@message.person_for(recipient)) },
        audience_label: @message.audience_label,
        channel_labels: @message.channel_labels,
        channels: channels,
        placeholders_filled_for: (recipient_name(person) if person && @message.uses_placeholders?),
        slack_text: (typed_text(@message.body_as_slack(recipient: person)) if channels.include?("slack")),
        email_subject: (typed_text(@message.subject_for(person) || "You have a new message from #{Current.event.name}") if channels.include?("email")),
        body_html: typed_text(@message.body_as_html(recipient: person)),
        sms_text: (typed_text(sms_text) if channels.include?("sms")),
        sms_length: sms_text.length,
        sms_segments: (sms_text.length / 160.0).ceil,
        scheduled_at: @message.scheduled_at,
        scheduled_in_future: scheduled_in_future?,
        url: message_admin_url(@message)
      }
    }
  end

  tool "Send a draft or scheduled message on its selected channels, which can include email and SMS. A future-dated message is scheduled. Screening may hold delivery for review.",
    name: "messages_send", access: :write, scope: "messages:write" do
    param :message_id, :string, "Message ID"
  end
  def send_message
    load_message!
    halt error: "This message has already been sent." unless editable?
    halt error: "Message body cannot be empty." if @message.body.blank?
    check_audience_filters!

    if scheduled_in_future?
      scheduled = @message.schedule!(sender: current_user)
      halt_for_message_errors!
      halt error: "This message changed while it was being scheduled. Refresh it and try again." unless scheduled || @message.pending_review?

      notice = "Message scheduled for #{@message.local_scheduled_at.strftime("%B %d, %Y at %l:%M %p %Z")}."
    elsif @message.send!(sender: current_user)
      notice = "Message is being sent to #{@message.recipient_count} recipients."
    else
      halt_for_message_errors!
      halt error: "This message has already been sent." unless @message.pending_review?
    end

    audit_message!(:send_now)
    render_message_notice(notice)
  end

  tool "Cancel a scheduled message or withdraw one waiting for review.", access: :write, scope: "messages:write" do
    param :message_id, :string, "Message ID"
  end
  def cancel
    load_message!
    @message.with_lock do
      was_held = @message.pending_review?
      halt error: "Only scheduled messages, or ones waiting for review, can be cancelled." unless @message.cancel!

      audit_message!(:cancel)
      render_message_notice(was_held ? Admin::MessagesController::WITHDRAWN : "Scheduled message has been cancelled.")
    end
  end

  tool "Permanently delete a message. Messages that are sending or completed cannot be deleted.", access: :write, scope: "messages:write" do
    param :message_id, :string, "Message ID"
  end
  def delete
    load_message!
    @message.with_lock do
      halt error: "Cannot delete a message that has been sent." if @message.sending? || @message.completed?

      @message.destroy!
      audit_message!(:record_destroy, changed_fields: {})
    end
    render json: { notice: "Draft deleted.", url: event_messages_url(Current.event) }
  end

  tool "Retry all failed deliveries. This can send email, SMS, Slack DMs, or push notifications again.", access: :write, scope: "messages:write" do
    param :message_id, :string, "Message ID"
  end
  def retry_failed
    load_message!
    count = @message.with_lock do
      count = @message.message_deliveries.failed.update_all(status: "pending", error_message: nil)
      halt error: "No failed deliveries to retry." if count.zero?

      @message.update!(status: :sending)
      audit_message!(:retry_failed)
      count
    end
    MessageDeliveryJob.perform_later(message_id: @message.id)
    render_message_notice("Retrying #{count} failed deliveries...")
  end

  tool "Send an already-sent message to people newly matching its audience. This can send email, SMS, Slack DMs, or push notifications.",
    access: :write, scope: "messages:write" do
    param :message_id, :string, "Message ID"
  end
  def send_to_new_recipients
    load_message!
    unless @message.can_send_to_new_recipients?
      halt error: (@message.sent_at.blank? ? "This message hasn't been sent yet." : "This message is still sending.")
    end

    added = @message.send_to_new_recipients!
    audit_message!(:send_to_new_recipients, changed_fields: {}, added: added)
    notice = added.zero? ? "No one new matches this audience." : "Sending to #{added} new #{"recipient".pluralize(added)}..."
    render_message_notice(notice)
  end

  private

  def load_message!(query = :update?)
    @message = Message.find(params[:message_id])
    authorize! @message.event, query
    Current.event = @message.event
  end

  def editable? = @message.draft? || @message.scheduled?

  def scheduled_in_future? = @message.scheduled_at.present? && @message.scheduled_at > Time.current

  def prepare_composition!
    attributes = params.permit(:audience, :body, :subject, :scheduled_at, channels: []).to_h.compact
    if attributes.key?("audience") && !AUDIENCES.include?(attributes["audience"])
      halt error: "Unknown message audience."
    end

    was_scheduled = @message.scheduled?
    @message.assign_attributes(attributes)
    @message.audience_filters = build_filters
    check_audience_filters!
    @message.status = :draft if attributes["scheduled_at"] == ""
    @message.validate!

    if attributes.key?("scheduled_at") && attributes["scheduled_at"] != "" && @message.scheduled_at.blank?
      halt error: "scheduled_at must be a valid ISO8601 time."
    end

    schedule = (was_scheduled || attributes.key?("scheduled_at")) && @message.scheduled_at.present?
    return [ false, nil ] unless schedule

    require_future_schedule!
    halt error: "Message body cannot be empty." if @message.body.blank?
    @message.blocked_content
    halt_for_message_errors!
    [ true, @message.screening_result(sender: current_user) ]
  end

  def require_future_schedule!
    halt error: "scheduled_at must be in the future." unless scheduled_in_future?
  end

  def save_composition!(action, schedule, flagged)
    if schedule
      require_future_schedule!
      @message.save_screened_schedule!(flagged, sender: current_user)
    else
      @message.save!
    end
    audit_message!(action)
  end

  def build_filters
    filters = @message.audience_filters.dup
    if @message.audience == "specific_participants"
      ids = params[:participant_event_ids]
      filters["participant_event_ids"] = ids.reject(&:blank?) unless ids.nil?
    elsif @message.will_save_change_to_audience?
      filters.delete("participant_event_ids")
    end
    ids = params[:group_ids]
    filters["group_ids"] = ids.reject(&:blank?) unless ids.nil?
    filters.compact_blank
  end

  def check_audience_filters!
    if @message.audience == "specific_participants" && @message.audience_filters["participant_event_ids"].blank?
      halt error: "Pass at least one participant_event_id for specific_participants."
    end
    if @message.audience == "attendees_in_groups" && @message.audience_filters["group_ids"].blank?
      halt error: "Pass at least one group_id for attendees_in_groups."
    end
  end

  def halt_for_message_errors!
    halt error: @message.errors.full_messages.to_sentence if @message.errors.any?
  end

  def audit_message!(action, changed_fields: @message.previous_changes.except("created_at", "updated_at"), **metadata)
    AuditLog.log!(action: action, record: @message, actor: current_user, event: Current.event,
      changed_fields: AuditLog.redact_sensitive_fields(@message, changed_fields), metadata: mcp_audit_metadata.merge(metadata))
    operation_context.audited!(@message)
  end

  def render_message_notice(notice)
    held = @message.pending_review?
    render json: serialize_message(@message, full: true).merge(
      notice: (held ? @message.held_notice : notice), held_for_review: held
    )
  end

  def view_recipients?
    EventPolicy.new(current_user, @message.event).view_participants?
  end

  def recipient_name(person)
    person_name(person.try(:display_name) || person.try(:full_name))
  end

  def serialize_failure(delivery)
    show_pii = !anonymized? && current_user.can_view_participant_pii?(Current.event)
    {
      id: delivery.id,
      participant_event_id: delivery.participant_event_id,
      guardian_id: delivery.guardian_id,
      name: recipient_name(delivery.recipient),
      channel: delivery.channel,
      recipient_identifier: delivery.recipient_identifier_for(show_pii: show_pii),
      error_message: (delivery.error_message_for(show_pii: show_pii) unless anonymized?),
      url: message_admin_url(@message)
    }
  end

  def serialize_message(m, full: false)
    base = { id: m.id, subject: m.subject, audience: m.audience_label, audience_key: m.audience,
             channels: m.channels, status: m.status, scheduled_at: m.scheduled_at, sent_at: m.sent_at,
             url: message_admin_url(m) }
    return without_typed_text(Message, base) unless full

    sender = m.sent_by_user
    sender_name = m.event.worker_hidden_from?(sender, current_user) ? sender.email : sender.display_name_or_fallback if sender
    base.merge!(body: m.body, recipient_count: m.recipient_count,
                sent_count: m.sent_count, failed_count: m.failed_count,
                sent_by: person_name(sender_name),
                participant_event_ids: (m.audience_filters["participant_event_ids"] || [] if view_recipients?),
                group_ids: m.audience_filters["group_ids"] || [],
                new_recipient_count: (m.new_recipients.count if m.can_send_to_new_recipients?),
                held_for_review: m.pending_review?,
                notice: (m.held_notice if m.pending_review?))
    without_typed_text(Message, base)
  end
end
