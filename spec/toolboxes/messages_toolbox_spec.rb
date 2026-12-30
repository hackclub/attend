require "rails_helper"

RSpec.describe MessagesToolbox, type: :toolbox do
  let(:event) { create(:event, timezone: "America/New_York") }
  let(:actor) { create(:event_role_assignment, event: event, role: :limited).user }
  let(:application) do
    Toolchest::OauthApplication.create!(name: "Messages Client", redirect_uri: "https://client.example.com/callback")
  end
  let(:message) do
    event.messages.create!(sent_by_user: actor, audience: "all_attendees", channels: [ "email" ], body: "Doors open at nine.")
  end
  let(:registration) { create(:participant_event, event: event, status: :complete) }

  before do
    allow(BroadcastScreener).to receive(:call).and_return(BroadcastScreener::Result.clear)
    allow(MessageDeliveryJob).to receive(:perform_later)
  end

  def run_tool(name, as: actor, scopes: "messages:read messages:write", **params)
    token = Toolchest::OauthAccessToken.create_for(application: application, resource_owner_id: as.id, scopes: scopes)
    auth = Toolchest::AuthContext.new(resource_owner: as, scopes: token.scopes_array, token: token)
    call_tool("messages_#{name}", params: params.stringify_keys, as: auth)
  end

  def json = JSON.parse(tool_response.content.first.fetch(:text))

  def audit(record, action)
    AuditLog.for_record(record).find_by!(action: action).tap do |log|
      expect(log.event_id).to eq(event.id)
      expect(log.actor).to eq(actor)
      expect(log.metadata["source"]).to eq("mcp")
    end
  end

  def flag_broadcasts
    allow(BroadcastScreener).to receive(:call).and_return(
      BroadcastScreener::Result.new(flagged: true, categories: [ "marketing" ], reason: "Promotion", flagged_by: "model")
    )
  end

  it "creates a draft and sends it via the namespaced send tool" do
    registration
    run_tool(:create, event_id: event.id, audience: "all_attendees", channels: [ "email" ], body: "Doors open at nine.")
    expect(tool_response).to be_success
    expect(tool_response).to suggest(:messages_send)
    draft = event.messages.find(json.fetch("id"))
    expect(draft).to be_draft
    audit(draft, :record_create)
    expect(MessageDeliveryJob).not_to have_received(:perform_later)

    run_tool(:send, message_id: draft.id)
    expect(tool_response).to be_success
    expect(json).to include("status" => "sending", "recipient_count" => 1)
    expect(draft.reload.message_deliveries.sole.participant_event_id).to eq(registration.id)
    expect(MessageDeliveryJob).to have_received(:perform_later).with(message_id: draft.id).once
    audit(draft, :send_now)

    run_tool(:send, message_id: draft.id)
    expect(tool_response).to include_text("This message has already been sent.")
  end

  it "schedules a future-dated draft through send, using the event's time zone" do
    message.update!(scheduled_at: "2035-06-03T09:00")
    run_tool(:send, message_id: message.id)
    expect(tool_response).to be_success
    expect(json.fetch("notice")).to include("9:00 AM EDT")
    expect(message.reload).to be_scheduled
    expect(message.scheduled_at).to eq(Time.utc(2035, 6, 3, 13))
    expect(MessageDeliveryJob).not_to have_received(:perform_later)
    audit(message, :send_now)
  end

  it "returns review holds from both immediate send and scheduled creation" do
    flag_broadcasts

    run_tool(:send, message_id: message.id)
    expect(tool_response).to be_success
    expect(json).to include("held_for_review" => true, "status" => "pending_review")
    expect(message.reload.pending_broadcast_review).to be_present
    audit(message, :send_now)

    run_tool(:create, event_id: event.id, audience: "all_attendees", channels: [ "email" ],
      body: "Event news.", scheduled_at: "2035-06-03T09:00")
    expect(tool_response).to be_success
    held = event.messages.find(json.fetch("id"))
    expect(held).to be_pending_review
    expect(held.pending_broadcast_review).to be_present
    expect(MessageDeliveryJob).not_to have_received(:perform_later)
    audit(held, :record_create)

    run_tool(:cancel, message_id: held.id)
    expect(json.fetch("notice")).to eq(Admin::MessagesController::WITHDRAWN)
    expect(held.reload).to be_draft
    audit(held, :cancel)
  end

  it "rejects a blank body on send and blocks private guardian links on create" do
    run_tool(:create, event_id: event.id, audience: "all_attendees", channels: [ "email" ])
    expect(tool_response).to be_success
    draft = event.messages.find(json.fetch("id"))
    run_tool(:send, message_id: draft.id)
    expect(tool_response).to include_text("Message body cannot be empty.")
    expect(draft.reload).to be_draft

    expect do
      run_tool(:create, event_id: event.id, audience: "all_attendees", channels: [ "email" ],
        body: "https://attend.hackclub.com/guardian/portal/abcdefghijklmnop")
    end.not_to change(Message, :count)
    expect(tool_response).to be_error
  end

  it "preserves omitted audience selections and replaces selections explicitly supplied" do
    message.update!(audience: "specific_participants", audience_filters: { participant_event_ids: [ registration.id ] })
    run_tool(:update, message_id: message.id, audience: "specific_participants", body: "A new body")
    expect(tool_response).to be_success
    expect(message.reload.audience_filters["participant_event_ids"]).to eq([ registration.id ])
    audit(message, :record_update)

    run_tool(:update, message_id: message.id, participant_event_ids: [])
    expect(tool_response).to include_text("at least one participant_event_id")
    expect(message.reload.audience_filters["participant_event_ids"]).to eq([ registration.id ])

    run_tool(:update, message_id: message.id, audience: "confirmed_attendees")
    expect(tool_response).to be_success
    expect(message.reload.audience_filters).not_to have_key("participant_event_ids")
  end

  it "keeps the group filter even when the caller restates or changes the audience" do
    group = create(:group, event: event)
    create(:group_membership, group: group, participant_event: registration)
    create(:participant_event, event: event, status: :complete)
    message.update!(audience: "attendees_in_groups", audience_filters: { group_ids: [ group.id ] },
      status: :scheduled, scheduled_at: 1.day.from_now)

    %w[attendees_in_groups confirmed_attendees].each do |audience|
      run_tool(:update, message_id: message.id, audience: audience)
      expect(tool_response).to be_success
      expect(message.reload.audience_filters).to include("group_ids" => [ group.id ])
      expect(message.recipient_count_estimate).to eq(1)
      expect(message).to be_scheduled
    end

    run_tool(:update, message_id: message.id, audience: "attendees_in_groups", group_ids: [])
    expect(tool_response).to include_text("at least one group_id")
    expect(message.reload.recipient_count_estimate).to eq(1)
  end

  it "screens before locking and refuses to overwrite a message changed during screening" do
    message.update!(status: :scheduled, scheduled_at: 1.day.from_now)
    open_transactions = Message.connection.open_transactions
    allow(BroadcastScreener).to receive(:call) do
      expect(Message.connection.open_transactions).to eq(open_transactions)
      Message.find(message.id).update!(body: "Concurrent edit")
      BroadcastScreener::Result.clear
    end

    run_tool(:update, message_id: message.id, body: "MCP edit")
    expect(tool_response).to include_text("changed while it was being edited")
    expect(message.reload.body).to eq("Concurrent edit")
    expect(message.screened_digest).to be_nil
  end

  it "refuses past times on create and update without changing the message" do
    past_time = 1.hour.ago.iso8601
    expect do
      run_tool(:create, event_id: event.id, audience: "all_attendees", channels: [ "email" ],
        body: "New message", scheduled_at: past_time)
    end.not_to change(Message, :count)
    expect(tool_response).to include_text("scheduled_at must be in the future")

    message.update!(status: :scheduled, scheduled_at: 1.day.from_now)
    expect do
      run_tool(:update, message_id: message.id, scheduled_at: past_time)
    end.not_to change { message.reload.scheduled_at }
    expect(tool_response).to include_text("scheduled_at must be in the future")
  end

  it "treats null composition values as omitted" do
    run_tool(:create, event_id: event.id, audience: "all_attendees", channels: [ "email" ],
      body: nil, scheduled_at: nil, group_ids: nil, participant_event_ids: nil)
    expect(tool_response).to be_success
    expect(json).to include("body" => "", "status" => "draft")

    group = create(:group, event: event)
    message.update!(audience: "attendees_in_groups", audience_filters: { group_ids: [ group.id ] },
      status: :scheduled, scheduled_at: 1.day.from_now)
    expect do
      run_tool(:update, message_id: message.id, audience: nil, channels: nil, body: nil, scheduled_at: nil, group_ids: nil)
    end.not_to change { message.reload.attributes.slice("status", "scheduled_at", "audience", "audience_filters", "channels", "body") }
    expect(tool_response).to be_success
  end

  it "refuses unknown audiences and channels" do
    run_tool(:create, event_id: event.id, audience: "unknown", channels: [ "email" ])
    expect(tool_response).to include_text("Unknown message audience")
    run_tool(:update, message_id: message.id, channels: [ "unknown" ])
    expect(tool_response).to include_text("contains invalid channels")
    expect(message.reload.channels).to eq([ "email" ])
  end

  it "screens changed scheduled content before delivering it and permits clearing a schedule" do
    message.schedule!(sender: actor)
    message.update!(scheduled_at: 1.day.from_now)
    flag_broadcasts

    run_tool(:update, message_id: message.id, body: "Event news.", scheduled_at: "2035-07-03T09:00")
    expect(tool_response).to be_success
    expect(message.reload).to be_pending_review
    expect(message.pending_broadcast_review).to be_present
    run_tool(:cancel, message_id: message.id)
    run_tool(:update, message_id: message.id, scheduled_at: "")
    expect(tool_response).to be_success
    expect(message.reload).to have_attributes(status: "draft", scheduled_at: nil)
  end

  it "lists one page of messages and shows the composer's enabled options" do
    old = message
    recent = event.messages.create!(sent_by_user: actor, audience: "all_attendees", channels: [ "email" ], body: "Newer")
    event.update!(groups_enabled: true)
    group = create(:group, event: event)
    allow(Setting).to receive(:twilio_enabled?).and_return(false)

    run_tool(:index, event_slug: event.slug, limit: 1)
    expect(json).to include("total" => 2, "next_offset" => 1)
    expect(json.fetch("messages").sole.fetch("id")).to eq(recent.id)
    run_tool(:index, event_slug: event.slug, limit: 1, offset: 1)
    expect(json.fetch("messages").sole.fetch("id")).to eq(old.id)
    expect(json.fetch("next_offset")).to be_nil

    run_tool(:options, event_id: event.id)
    expect(json.fetch("channels")).to include(a_hash_including("value" => "sms", "disabled" => true))
    expect(json.fetch("groups")).to include(a_hash_including("id" => group.id))
  end

  it "previews a draft using a recipient's name" do
    registration.participant.update!(preferred_name: "Marlow")
    message.update!(body: "Hello {{first_name}}")

    run_tool(:preview, message_id: message.id)
    expect(tool_response).to be_success
    expect(json.fetch("preview")).to include("total_count" => 1, "body_html" => a_string_including("Hello Marlow"))
  end

  describe "broadcast text privacy" do
    let(:subject) { "Collection for Wrenna Quill at 12 Osier Row" }
    let(:body) { "Hello {{first_name}}, Wrenna Quill lives at 12 Osier Row." }

    before do
      registration.participant.update!(preferred_name: "Marlow")
      message.update!(subject: subject, body: body, channels: %w[email slack sms])
    end

    context "on an anonymized read-only connection" do
      before do
        McpConnectionSetting.create!(application: application, resource_owner_id: actor.id).anonymize!(:consent)
      end

      %w[draft scheduled completed].each do |status|
        it "withholds literal subject and body text from #{status} message lists and details" do
          message.update!(status: status)

          run_tool(:index, event_id: event.id, scopes: "messages:read")
          expect(tool_response).to be_success
          expect(json.fetch("messages").sole).to include("id" => message.id, "subject" => "[redacted]", "status" => status)
          expect(tool_response.text).not_to match(/Wrenna|Quill|Osier/)

          run_tool(:show, message_id: message.id, scopes: "messages:read")
          expect(tool_response).to be_success
          expect(json).to include("id" => message.id, "subject" => "[redacted]", "body" => "[redacted]",
            "recipient_count" => 0, "status" => status)
          expect(tool_response.text).not_to match(/Wrenna|Quill|Osier/)
        end
      end

      %w[draft scheduled].each do |status|
        it "withholds every rendered text variant from a #{status} preview" do
          message.update!(status: status)

          run_tool(:preview, message_id: message.id, scopes: "messages:read")
          expect(tool_response).to be_success
          expect(json.fetch("preview")).to include(
            "email_subject" => "[redacted]", "body_html" => "[redacted]",
            "slack_text" => "[redacted]", "sms_text" => "[redacted]",
            "total_count" => 1, "channels" => %w[email slack sms], "placeholders_filled_for" => nil
          )
          expect(tool_response.text).not_to match(/Wrenna|Quill|Osier|Marlow/)
        end
      end

      it "preserves absent subject and empty body values" do
        message.update!(subject: nil, body: "")

        run_tool(:show, message_id: message.id, scopes: "messages:read")
        expect(tool_response).to be_success
        expect(json).to include("subject" => nil, "body" => "")
      end
    end

    it "keeps original and personalized text on a non-anonymized connection" do
      run_tool(:index, event_id: event.id, scopes: "messages:read")
      expect(tool_response).to be_success
      expect(json.fetch("messages").sole.fetch("subject")).to eq(subject)

      run_tool(:show, message_id: message.id, scopes: "messages:read")
      expect(tool_response).to be_success
      expect(json).to include("subject" => subject, "body" => body)

      run_tool(:preview, message_id: message.id, scopes: "messages:read")
      expect(tool_response).to be_success
      expect(json.fetch("preview")).to include(
        "email_subject" => subject, "body_html" => a_string_including("Hello Marlow, Wrenna Quill lives at 12 Osier Row."),
        "slack_text" => a_string_including("Hello Marlow, Wrenna Quill lives at 12 Osier Row."),
        "sms_text" => a_string_including("Hello Marlow, Wrenna Quill lives at 12 Osier Row.")
      )
    end
  end

  it "cancels a scheduled message and deletes it with the API's audit actions" do
    message.update!(status: :scheduled, scheduled_at: 1.day.from_now)

    run_tool(:cancel, message_id: message.id)
    expect(json).to include("status" => "cancelled")
    audit(message, :cancel)
    run_tool(:delete, message_id: message.id)
    expect(json).to include("notice" => "Draft deleted.")
    expect(Message.exists?(message.id)).to be false
    audit(message, :record_destroy)
  end

  it "paginates failed deliveries, respects contact visibility and retries only failures" do
    message.update!(status: :failed, sent_at: 1.hour.ago)
    failed = message.message_deliveries.create!(participant_event: registration, status: :failed, channel: "sms",
      recipient_phone: "+14155550111", error_message: "Could not reach +14155550111")
    delivered = message.message_deliveries.create!(participant_event: registration, status: :delivered, channel: "email")

    run_tool(:show, message_id: message.id)
    expect(json.fetch("failed_deliveries").sole).to include("id" => failed.id, "recipient_identifier" => nil, "error_message" => "Could not reach [hidden]")
    expect(json.fetch("failed_delivery_paging")).to include("total" => 1, "next_offset" => nil)

    run_tool(:retry_failed, message_id: message.id)
    expect(json.fetch("notice")).to eq("Retrying 1 failed deliveries...")
    expect(failed.reload).to have_attributes(status: "pending", error_message: nil)
    expect(delivered.reload).to be_delivered
    expect(MessageDeliveryJob).to have_received(:perform_later).with(message_id: message.id).once
    audit(message, :retry_failed)

    run_tool(:retry_failed, message_id: message.id)
    expect(tool_response).to include_text("No failed deliveries to retry.")
  end

  it "sends to new recipients only and audits a repeated attempt" do
    message.update!(status: :completed, sent_at: 1.hour.ago)
    registration

    run_tool(:send_to_new_recipients, message_id: message.id)
    expect(json.fetch("notice")).to eq("Sending to 1 new recipient...")
    delivery = message.reload.message_deliveries.sole
    expect(delivery).to be_catch_up

    run_tool(:send_to_new_recipients, message_id: message.id)
    expect(json.fetch("notice")).to eq("No one new matches this audience.")
    expect(MessageDeliveryJob).to have_received(:perform_later).with(message_id: message.id, delivery_ids: [ delivery.id ]).once
    expect(AuditLog.for_record(message).where(action: :send_to_new_recipients).pluck(:metadata))
      .to contain_exactly(a_hash_including("added" => 1), a_hash_including("added" => 0))
  end

  it "refuses to edit, preview, cancel, or delete completed messages" do
    message.update!(status: :completed, sent_at: 1.hour.ago)

    %i[update preview cancel delete].each do |tool|
      run_tool(tool, message_id: message.id)
      expect(tool_response).to be_error
    end
    expect(message.reload).to be_completed
  end

  it "refuses composer actions for read-only staff without hiding their delivery counts" do
    reader = create(:user, global_role: :read_only)
    run_tool(:index, event_id: event.id, as: reader)
    expect(tool_response).to be_success
    run_tool(:show, message_id: message.id, as: reader)
    expect(tool_response).to be_success
    expect(json).not_to have_key("failed_deliveries")

    run_tool(:options, event_id: event.id, as: reader)
    expect(tool_response).to be_error
    run_tool(:create, event_id: event.id, audience: "all_attendees", channels: [ "email" ], body: "Hello", as: reader)
    expect(tool_response).to be_error

    %i[preview send update cancel delete retry_failed send_to_new_recipients].each do |tool|
      run_tool(tool, message_id: message.id, as: reader)
      expect(tool_response).to include_text("not authorized")
    end
  end

  it "checks connection event restrictions on every message tool" do
    allowed = create(:event)
    create(:event_role_assignment, event: allowed, user: actor)
    McpConnectionSetting.create!(application: application, resource_owner_id: actor.id).narrow_events!([ allowed.id ])

    %i[index options].each do |tool|
      run_tool(tool, event_id: event.id)
      expect(tool_response).to include_text("scoped to")
    end
    run_tool(:create, event_id: event.id, audience: "all_attendees", channels: [ "email" ], body: "Hello")
    expect(tool_response).to include_text("scoped to")
    %i[show preview send update cancel delete retry_failed send_to_new_recipients].each do |tool|
      run_tool(tool, message_id: message.id)
      expect(tool_response).to include_text("scoped to")
    end
  end
end
