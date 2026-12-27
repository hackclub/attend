require "rails_helper"

RSpec.describe "Api::V1::Messages", type: :request do
  include ActiveJob::TestHelper

  let(:event) { create(:event) }
  let(:user) do
    create(:user, name: "Ops", email: "ops-api-messages@example.com").tap do |u|
      EventRoleAssignment.create!(user: u, event: event, role: "ops")
    end
  end
  let(:headers) { { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" } }
  let(:json) { JSON.parse(response.body) }

  def draft(**attrs)
    event.messages.create!({ sent_by_user: user, audience: "confirmed_attendees", channels: [ "email" ], subject: "Hi", body: "<p>Hello</p>", status: :draft }.merge(attrs))
  end

  it "refuses someone without access to the event" do
    outsider = create(:user, email: "outsider-api-messages@example.com")
    get api_v1_event_messages_path(event), headers: { "Authorization" => "Bearer #{MobileToken.generate_for(outsider).token}" }

    expect(response).to have_http_status(:forbidden)
  end

  describe "POST create" do
    it "saves a draft owned by the caller, folding picks into audience_filters" do
      pe = create(:participant_event, event: event, status: :complete)

      expect {
        post api_v1_event_messages_path(event), headers: headers, as: :json, params: {
          message: { audience: "specific_participants", channels: [ "email" ], subject: "Hi", body: "<p>Hello</p>", participant_event_ids: [ pe.id ] }
        }
      }.to change(Message, :count).by(1)

      expect(response).to have_http_status(:created)
      message = Message.last
      expect(message).to have_attributes(status: "draft", sent_by_user: user)
      expect(message.audience_filters).to eq("participant_event_ids" => [ pe.id ])
      expect(json["message"]["participant_event_ids"]).to eq([ pe.id ])
    end

    it "starts a draft with no body as an empty one" do
      post api_v1_event_messages_path(event), headers: headers, as: :json, params: { message: { audience: "confirmed_attendees", channels: [ "email" ] } }

      expect(response).to have_http_status(:created)
      expect(Message.last.body).to eq("")
    end

    it "reports validation errors" do
      post api_v1_event_messages_path(event), headers: headers, as: :json, params: { message: { audience: "confirmed_attendees", channels: [], body: "x" } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["errors"]).to be_present
    end
  end

  describe "GET preview" do
    it "counts recipients and renders each channel" do
      create(:participant_event, event: event, status: :complete)
      message = draft(channels: %w[email sms slack], body: "<p>Hello <strong>there</strong></p>")

      get preview_api_v1_event_message_path(event, message), headers: headers

      expect(json["preview"]).to include("total_count" => 1, "sms_text" => "Hello there", "slack_text" => "Hello *there*")
      expect(json["preview"]["recipient_names"].size).to eq(1)
    end

    it "fills placeholders in for the first recipient" do
      create(:participant_event, event: event, status: :complete, participant: create(:participant, preferred_name: "Alex"))
      message = draft(channels: %w[email sms], subject: "{{first_name}}!", body: "<p>Hi {{first_name}}</p>")

      get preview_api_v1_event_message_path(event, message), headers: headers

      expect(json["preview"]).to include("placeholders_filled_for" => "Alex", "email_subject" => "Alex!",
        "sms_text" => "Hi Alex", "body_html" => "<p>Hi Alex</p>")
    end
  end

  describe "POST send_now" do
    it "sends a draft once" do
      create(:participant_event, event: event, status: :complete)
      message = draft

      expect {
        post send_now_api_v1_event_message_path(event, message), headers: headers
      }.to have_enqueued_job(MessageDeliveryJob)
      expect(message.reload).to be_sending

      post send_now_api_v1_event_message_path(event, message), headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
      expect(json["error"]).to eq("This message has already been sent.")
    end

    it "doesn't call a message held when it changed while being scheduled" do
      message = draft(scheduled_at: 1.day.from_now)
      allow_any_instance_of(Message).to receive(:schedule!).and_return(false)

      post send_now_api_v1_event_message_path(event, message), headers: headers

      expect(message.reload).to be_draft
      expect(json["error"]).to include("changed while it was being scheduled")
    end

    it "schedules a message whose time is still ahead" do
      message = draft(scheduled_at: 1.day.from_now)

      post send_now_api_v1_event_message_path(event, message), headers: headers

      expect(message.reload).to be_scheduled
      expect(json["notice"]).to start_with("Message scheduled for")
    end
  end

  describe "PATCH update" do
    it "refuses to edit a sent message" do
      message = draft(status: :completed, sent_at: 1.hour.ago)

      patch api_v1_event_message_path(event, message), headers: headers, as: :json, params: { message: { subject: "Changed" } }

      expect(response).to have_http_status(:unprocessable_entity)
      expect(message.reload.subject).to eq("Hi")
    end
  end

  describe "GET show" do
    it "hides SMS numbers from PII-restricted roles" do
      user.event_role_assignments.update_all(role: "limited")
      pe = create(:participant_event, event: event, status: :complete)
      message = draft(channels: %w[sms email], status: :completed, sent_at: 1.hour.ago)
      message.message_deliveries.create!(participant_event: pe, channel: "sms", recipient_phone: "+12025551234", status: :delivered)
      message.message_deliveries.create!(participant_event: pe, channel: "email", recipient_email: "p@example.com", status: :failed)

      get api_v1_event_message_path(event, message), headers: headers

      deliveries = json["message"]["recipients"].sole["deliveries"].index_by { |d| d["channel"] }
      expect(deliveries["sms"]["recipient_identifier"]).to be_nil
      expect(deliveries["email"]["recipient_identifier"]).to eq("p@example.com")
    end

    it "hides guardian contact details from PII-restricted roles, error messages included" do
      user.event_role_assignments.update_all(role: "limited")
      guardian = create(:guardian, email: "made-up-guardian@example.com")
      message = draft(audience: "all_guardians", channels: %w[email], status: :completed, sent_at: 1.hour.ago)
      message.message_deliveries.create!(guardian: guardian, channel: "email", recipient_email: guardian.email,
        status: :failed, error_message: "Invalid 'To' address: 'made-up-guardian@example.com'")

      get api_v1_event_message_path(event, message), headers: headers

      recipient = json["message"]["recipients"].sole
      expect(recipient["kind"]).to eq("guardian")
      expect(recipient["deliveries"].sole["recipient_identifier"]).to be_nil
      expect(recipient["deliveries"].sole["error_message"]).to eq("Invalid 'To' address: '[hidden]'")
      expect(response.body).not_to include("made-up-guardian@example.com")
    end

    it "shows guardian contact details to roles with PII access" do
      guardian = create(:guardian, email: "made-up-guardian@example.com")
      message = draft(audience: "all_guardians", channels: %w[email], status: :completed, sent_at: 1.hour.ago)
      message.message_deliveries.create!(guardian: guardian, channel: "email", recipient_email: guardian.email, status: :delivered)

      get api_v1_event_message_path(event, message), headers: headers

      expect(json["message"]["recipients"].sole["deliveries"].sole["recipient_identifier"]).to eq("made-up-guardian@example.com")
    end
  end

  # They can read what was sent, but not who is registered.
  describe "for read-only staff" do
    let!(:participant_event) do
      create(:participant_event, event: event, status: :complete,
        participant: create(:participant, preferred_name: "Marigold", email: "marigold@example.com", phone: "+14155550142"))
    end
    let(:message) do
      draft(status: :completed, channels: %w[email sms], audience: "specific_participants", recipient_count: 1, sent_count: 1,
        audience_filters: { "participant_event_ids" => [ participant_event.id ] }).tap do |message|
        %w[email sms].each { |channel| message.message_deliveries.create!(channel: channel, participant_event: participant_event, status: :delivered) }
      end
    end
    let(:event_read_only) { create(:event_role_assignment, event: event, role: "read_only").user }
    let(:global_read_only) { create(:user, global_role: "read_only") }

    def headers_for(user) = { "Authorization" => "Bearer #{MobileToken.generate_for(user).token}" }

    it "shows a sent message and its counts without the recipients" do
      [ event_read_only, global_read_only ].each do |reader|
        get api_v1_event_message_path(event, message), headers: headers_for(reader)

        expect(response).to have_http_status(:ok)
        expect(JSON.parse(response.body)["message"]).to include("body" => "<p>Hello</p>", "recipient_count" => 1, "sent_count" => 1,
          "recipients" => [], "participant_event_ids" => [])
        expect(response.body).not_to include("Marigold", "marigold@example.com", "4155550142")
      end
    end

    it "refuses the composer's pick lists and preview" do
      unsent = draft

      [ event_read_only, global_read_only ].each do |reader|
        [ options_api_v1_event_messages_path(event), preview_api_v1_event_message_path(event, unsent) ].each do |path|
          get path, headers: headers_for(reader)

          expect(response).to have_http_status(:forbidden)
          expect(response.body).not_to include("Marigold")
        end
      end
    end

    it "leaves both to the roles that compose" do
      get options_api_v1_event_messages_path(event), headers: headers
      expect(json["participants"].map { |p| p["email"] }).to eq([ "marigold@example.com" ])

      get api_v1_event_message_path(event, message), headers: headers
      expect(JSON.parse(response.body)["message"]["recipients"].sole["name"]).to eq("Marigold")
    end
  end

  describe "POST retry_delivery" do
    it "requeues one failed delivery" do
      pe = create(:participant_event, event: event, status: :complete)
      message = draft(status: :failed, sent_at: 1.hour.ago)
      delivery = message.message_deliveries.create!(participant_event: pe, channel: "email", recipient_email: "p@example.com", status: :failed, error_message: "Bounced")

      expect {
        post retry_delivery_api_v1_event_message_path(event, message), params: { delivery_id: delivery.id }, headers: headers
      }.to have_enqueued_job(SingleDeliveryJob)

      expect(delivery.reload).to have_attributes(status: "pending", error_message: nil)
    end
  end

  describe "DELETE destroy" do
    it "deletes a draft but not a sent message" do
      sent = draft(status: :completed, sent_at: 1.hour.ago)
      delete api_v1_event_message_path(event, sent), headers: headers
      expect(response).to have_http_status(:unprocessable_entity)

      message = draft
      expect { delete api_v1_event_message_path(event, message), headers: headers }.to change(Message, :count).by(-1)
    end
  end
end
