require "rails_helper"

RSpec.describe "Admin::Messages", type: :request do
  include Devise::Test::IntegrationHelpers
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { User.create!(email: "admin-test@example.com", name: "Admin", global_role: "global_admin") }
  let(:event) { create(:event) }

  before { sign_in admin }

  describe "POST create with a guardian portal link" do
    let(:portal_link) { "https://attend.example.com/guardian/portal/#{SecureRandom.urlsafe_base64(32)}" }

    def create_message(body, format: nil)
      post admin_event_messages_path(event_slug: event.slug, format: format),
        params: { message: { subject: "Hi", body: body, audience: "all_guardians", channels: [ "email" ] } }
    end

    [ true ].each do |console|
      it "refuses the draft and says why (console: #{console})" do
        expect { create_message(%(<p>Open <a href="#{portal_link}">your portal</a></p>)) }.not_to change(Message, :count)
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.body).to include("guardian portal link")
      end
    end

    it "returns the reason to the JSON save too" do
      expect { create_message("<p>#{portal_link}</p>", format: :json) }.not_to change(Message, :count)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["errors"].to_sentence).to include("guardian portal link")
    end

    it "still saves an ordinary message" do
      expect { create_message("<p>Doors open at 9am.</p>") }.to change(Message, :count).by(1)
      expect(response).to have_http_status(:redirect)
    end
  end

  describe "GET new" do
    context "with the admin console beta" do
      it "renders the sentence-case compose form without creating a draft" do
        expect {
          get new_admin_event_message_path(event_slug: event.slug)
        }.not_to change(Message, :count)

        expect(response).to have_http_status(:ok)
        expect(response.body).to include("Compose message")
      end

      it "frames the form as step 1 of 2 with a tile per channel saying what it does" do
        get new_admin_event_message_path(event_slug: event.slug)

        page = Nokogiri::HTML(response.body)
        expect(page.at_css(".cs-wizard-nav [aria-current='step']").text).to eq("Write message")
        expect(page.css(".cs-tiles-row .cs-tile input[name='message[channels][]']").map { |input| input["value"] })
          .to eq(Message::CHANNELS.keys.map(&:to_s))
        expect(page.at_css("#channel_push").ancestors(".cs-tile").first.text).to include("Shows the subject, or the start of the message.")
        expect(page.at_css("[data-tinymce-placeholders-value]")["data-tinymce-placeholders-value"])
          .to eq(Message::PLACEHOLDERS.to_json)
      end
    end
  end

  describe "GET index" do
    context "with the admin console beta" do
      it "shows each message's body as text, with placeholders left as written" do
        event.messages.create!(audience: "confirmed_attendees", channels: [ "email" ], subject: "Test",
          body: "<p>{{first_name}} &amp; friends</p>", sent_by_user: admin, status: :draft)

        get admin_event_messages_path(event_slug: event.slug)

        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("&lt;p&gt;")
        expect(Nokogiri::HTML(response.body).text).to include("{{first_name}} & friends")
      end
    end
  end

  describe "POST create" do
    let(:params) do
      { message: { audience: "confirmed_attendees", channels: [ "slack" ], subject: "Hi", body: "<p>Hello</p>" } }
    end

    it "creates a draft owned by the current user and redirects to preview" do
      expect {
        post admin_event_messages_path(event_slug: event.slug), params: params
      }.to change(Message, :count).by(1)

      message = Message.last
      expect(message.status).to eq("draft")
      expect(message.sent_by_user).to eq(admin)
      expect(message.body).to eq("<p>Hello</p>")
      expect(response).to redirect_to(preview_admin_event_message_path(event_slug: event.slug, id: message))
    end

    it "responds with JSON for autosave including the update url" do
      post admin_event_messages_path(event_slug: event.slug, format: :json), params: params

      expect(response).to have_http_status(:ok)
      body = JSON.parse(response.body)
      expect(body["success"]).to be(true)
      expect(body["update_url"]).to be_present
      expect(body["edit_url"]).to be_present
    end
  end

  describe "POST send_now" do
    let(:message) do
      event.messages.create!(audience: "confirmed_attendees", channels: [ "email" ], body: "<p>Hello</p>",
        sent_by_user: admin, status: :draft)
    end

    let(:message_send_logs) { AuditLog.where(action: "send_now", record_type: "Message") }

    before do
      create(:participant_event, event: event, status: :complete)
      # Devise's trackable updates the user on the session's first request,
      # and the audit logger would log that instead of the message. Spend it.
      get admin_event_message_path(event_slug: event.slug, id: message)
    end

    it "sends a draft and audit-logs the send" do
      expect {
        post send_now_admin_event_message_path(event_slug: event.slug, id: message)
      }.to change(MessageDelivery, :count).by(1)
        .and change(message_send_logs, :count).by(1)

      expect(message.reload).to be_sending
      expect(flash[:notice]).to eq("Message is being sent to 1 recipient.")
    end

    it "refuses a message that was sent after it was loaded, without logging a second send" do
      # Simulate a double-click: another request wins the row lock and sends
      # the message between this request's load and its send!.
      raced = false
      allow_any_instance_of(Message).to receive(:send!).and_wrap_original do |original, *args, **kwargs|
        unless raced
          raced = true
          Message.find(original.receiver.id).send!
        end
        original.call(*args, **kwargs)
      end

      expect {
        post send_now_admin_event_message_path(event_slug: event.slug, id: message)
      }.to change(MessageDelivery, :count).by(1)


      expect(response).to redirect_to(admin_event_message_path(event_slug: event.slug, id: message))
      expect(flash[:alert]).to eq("This message has already been sent.")
      expect(message.reload).to be_sending
    end
  end

  describe "POST send_to_new_recipients" do
    let(:message) do
      event.messages.create!(audience: "confirmed_attendees", channels: [ "email" ], body: "<p>Hello</p>",
        sent_by_user: admin, status: :draft)
    end

    def send_and_complete(message)
      message.send!
      message.update!(status: :completed)
    end

    it "sends a completed message to people who joined the audience since" do
      create(:participant_event, event: event, status: :complete)
      send_and_complete(message)
      travel 2.minutes
      latecomer = create(:participant_event, event: event, status: :complete)

      get admin_event_message_path(event_slug: event.slug, id: message)
      expect(response.body).to include("Send to 1 new recipient")

      expect {
        post send_to_new_recipients_admin_event_message_path(event_slug: event.slug, id: message)
      }.to change(MessageDelivery, :count).by(1)

      expect(message.message_deliveries.last.participant_event).to eq(latecomer)
      expect(response).to redirect_to(admin_event_message_path(event_slug: event.slug, id: message))
      expect(flash[:notice]).to eq("Sending to 1 new recipient...")

      get admin_event_message_path(event_slug: event.slug, id: message)
      expect(response.body).not_to include("New Recipient")
      expect(response.body).to include("Sent later")
    end

    it "offers the button and marks late deliveries in the admin console beta" do
      create(:participant_event, event: event, status: :complete)
      send_and_complete(message)
      travel 2.minutes
      create(:participant_event, event: event, status: :complete)

      get admin_event_message_path(event_slug: event.slug, id: message)
      expect(response.body).to include("Send to 1 new recipient")

      post send_to_new_recipients_admin_event_message_path(event_slug: event.slug, id: message)
      get admin_event_message_path(event_slug: event.slug, id: message)
      expect(response.body).not_to include("Send to 1 new recipient")
      expect(response.body).to include("Sent later")
    end

    it "hides the button while the message is still sending and shows it once completed" do
      create(:participant_event, event: event, status: :complete)
      message.send!
      travel 2.minutes
      create(:participant_event, event: event, status: :complete)

      expect(message.reload).to be_sending
      get admin_event_message_path(event_slug: event.slug, id: message)
      expect(response.body).not_to include("New Recipient")

      message.update!(status: :completed)
      get admin_event_message_path(event_slug: event.slug, id: message)
      expect(response.body).to include("Send to 1 new recipient")
    end

    it "offers the button on a failed message" do
      create(:participant_event, event: event, status: :complete)
      message.send!
      message.update!(status: :failed)
      travel 2.minutes
      create(:participant_event, event: event, status: :complete)

      get admin_event_message_path(event_slug: event.slug, id: message)
      expect(response.body).to include("Send to 1 new recipient")
    end

    it "tells staff when no one new matches" do
      create(:participant_event, event: event, status: :complete)
      send_and_complete(message)

      expect {
        post send_to_new_recipients_admin_event_message_path(event_slug: event.slug, id: message)
      }.not_to change(MessageDelivery, :count)

      expect(flash[:notice]).to eq("No one new matches this audience.")
    end

    it "pluralises the notice for several new recipients" do
      create(:participant_event, event: event, status: :complete)
      send_and_complete(message)
      travel 2.minutes
      create_list(:participant_event, 2, event: event, status: :complete)

      expect {
        post send_to_new_recipients_admin_event_message_path(event_slug: event.slug, id: message)
      }.to change(MessageDelivery, :count).by(2)

      expect(flash[:notice]).to eq("Sending to 2 new recipients...")
    end

    it "refuses a message that is still sending" do
      create(:participant_event, event: event, status: :complete)
      message.send!
      create(:participant_event, event: event, status: :complete)

      expect {
        post send_to_new_recipients_admin_event_message_path(event_slug: event.slug, id: message)
      }.not_to change(MessageDelivery, :count)

      expect(flash[:alert]).to eq("This message is still sending.")
    end

    it "refuses a message that hasn't been sent" do
      create(:participant_event, event: event, status: :complete)

      expect {
        post send_to_new_recipients_admin_event_message_path(event_slug: event.slug, id: message)
      }.not_to change(MessageDelivery, :count)

      expect(flash[:alert]).to eq("This message hasn't been sent yet.")
    end

    it "refuses a cancelled scheduled message" do
      create(:participant_event, event: event, status: :complete)
      message.update!(status: :cancelled, scheduled_at: 1.day.from_now)

      expect {
        post send_to_new_recipients_admin_event_message_path(event_slug: event.slug, id: message)
      }.not_to change(MessageDelivery, :count)
    end
  end

  describe "POST upload_image" do
    def upload(path, content_type)
      post upload_image_admin_event_messages_path(event_slug: event.slug),
        params: { file: Rack::Test::UploadedFile.new(path, content_type) }, as: :multipart
    end

    it "stores the image for this event and returns where the editor should show it" do
      upload(file_fixture("headshot.png"), "image/png")

      expect(response).to have_http_status(:ok)
      location = response.parsed_body["location"]
      blob = ActiveStorage::Blob.find_signed(location[Message::IMAGE_SRC_PATTERN, 1])
      expect(location).to eq(rails_blob_path(blob, only_path: true))
      expect(blob.metadata[Message::IMAGE_EVENT_KEY]).to eq(event.id)
    end

    it "cleans the image up later if no message ends up using it, and resizes it in the background" do
      expect { upload(file_fixture("headshot.png"), "image/png") }
        .to have_enqueued_job(ActiveStorage::PurgeJob)
        .and have_enqueued_job(ActiveStorage::TransformJob)
    end

    it "turns away a request without a file" do
      post upload_image_admin_event_messages_path(event_slug: event.slug), params: {}, as: :multipart

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Please choose an image.")
    end

    it "turns away a file that isn't an image" do
      expect { upload(file_fixture("evidence.txt"), "text/plain") }.not_to change(ActiveStorage::Blob, :count)

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to eq("Choose a JPEG, PNG, GIF, or WebP image.")
    end
  end

  describe "GET show" do
    let(:message) do
      event.messages.create!(audience: "confirmed_attendees", channels: [ "email" ], body: "<p>Hello</p>",
        sent_by_user: admin, status: :draft)
    end

    # Turbo only reads data-turbo-confirm; a bare data-confirm sends on the
    # first click.
    def send_now_form
      Nokogiri::HTML(response.body).at_css("form[action='#{send_now_admin_event_message_path(event_slug: event.slug, id: message)}']")
    end

    it "asks before sending a draft" do
      get admin_event_message_path(event_slug: event.slug, id: message)

      expect(send_now_form["data-turbo-confirm"]).to eq("Are you sure you want to send this message now?")
    end

    context "with the admin console beta" do
      it "asks before sending a draft" do
        get admin_event_message_path(event_slug: event.slug, id: message)

        expect(send_now_form["data-turbo-confirm"]).to eq("Are you sure you want to send this message now?")
      end
    end
  end

  describe "scheduling on the event's clock" do
    let(:event) { create(:event, timezone: "Pacific Time (US & Canada)") }
    let(:params) do
      { message: { audience: "confirmed_attendees", channels: [ "email" ], body: "<p>Hello</p>",
                   scheduled_at: "2030-07-12T09:30" } }
    end

    def page_text
      Nokogiri::HTML(response.body).text.squish
    end

    [ true ].each do |console|
      context(console ? "with the admin console beta" : "in the original admin") do
        it "reads the send time in the event's time zone and shows it back that way" do
          travel_to Time.utc(2030, 1, 1, 12, 0) do
            post admin_event_messages_path(event_slug: event.slug), params: params
            message = Message.last
            expect(message.scheduled_at).to eq(Time.utc(2030, 7, 12, 16, 30))

            get edit_admin_event_message_path(event_slug: event.slug, id: message)
            field = Nokogiri::HTML(response.body).at_css("input[name='message[scheduled_at]']")
            expect(field["value"]).to eq("2030-07-12T09:30")
            expect(field["lang"]).to eq("en-GB")
            expect(field["min"]).to eq("2030-01-01T04:00:00")
            expect(page_text).to include("In the event's time zone: Pacific Time (US & Canada).")

            get preview_admin_event_message_path(event_slug: event.slug, id: message)
            expect(page_text).to include(console ? "July 12, 2030, 09:30 (UTC-7:00)" : "July 12, 2030 at 9:30 AM PDT")

            post send_now_admin_event_message_path(event_slug: event.slug, id: message)
            expect(message.reload).to be_scheduled
            expect(flash[:notice].squish).to eq("Message scheduled for July 12, 2030 at 9:30 AM PDT.")
          end
        end
      end
    end
  end

  describe "GET show" do
    let(:message) do
      event.messages.create!(audience: "all_attendees", channels: [ "email" ], subject: "Made-up update",
        body: "Hello", sent_by_user: admin, status: :completed, sent_at: 1.hour.ago)
    end

    def deliver_to_new_participant
      participant_event = create(:participant_event, event: event, status: :complete)
      MessageDelivery.create!(message: message, participant_event: participant_event, channel: "email",
        status: "delivered", delivered_at: 30.minutes.ago)
    end

    def queries_for_show
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        get admin_event_message_path(event, message)
      end
      expect(response).to have_http_status(:ok)
      count
    end

    [ true ].each do |console|
      it "loads recipients in bulk rather than one per delivery (console: #{console})" do
        2.times { deliver_to_new_participant }
        queries_for_show # warm-up
        baseline = queries_for_show

        3.times { deliver_to_new_participant }

        expect(queries_for_show).to eq(baseline)
      end
    end

    context "for a PII-restricted role" do
      let(:limited) do
        create(:user, email: "limited-messages@example.com").tap do |u|
          EventRoleAssignment.create!(user: u, event: event, role: "limited")
        end
      end

      before { sign_in limited }

      it "hides guardian emails and phone numbers but keeps attendee emails" do
        guardian = create(:guardian, email: "made-up-guardian@example.com")
        MessageDelivery.create!(message: message, guardian: guardian, channel: "email", recipient_email: guardian.email,
          status: "failed", error_message: "Invalid 'To' address: 'made-up-guardian@example.com'")
        MessageDelivery.create!(message: message, guardian: guardian, channel: "sms", recipient_phone: "+12025559876",
          status: "delivered", delivered_at: 30.minutes.ago)
        participant_event = create(:participant_event, event: event, status: :complete)
        MessageDelivery.create!(message: message, participant_event: participant_event, channel: "email",
          recipient_email: "made-up-attendee@example.com", status: "delivered", delivered_at: 30.minutes.ago)

        get admin_event_message_path(event, message)

        expect(response).to have_http_status(:ok)
        expect(response.body).not_to include("made-up-guardian@example.com")
        expect(response.body).not_to include("+12025559876")
        expect(response.body).to include("made-up-attendee@example.com")
      end
    end
  end

  describe "GET preview" do
    let(:message) do
      event.messages.create!(audience: "all_attendees", channels: [ "email" ], subject: "Made-up update",
        body: "Hello", sent_by_user: admin, status: :draft)
    end

    def queries_for_preview
      count = 0
      counter = ->(*, payload) { count += 1 unless payload[:name] == "SCHEMA" || payload[:cached] }
      ActiveSupport::Notifications.subscribed(counter, "sql.active_record") do
        get preview_admin_event_message_path(event, message)
      end
      expect(response).to have_http_status(:ok)
      count
    end

    it "loads the listed recipients' names in bulk" do
      2.times { create(:participant_event, event: event, status: :complete) }
      queries_for_preview # warm-up
      baseline = queries_for_preview

      3.times { create(:participant_event, event: event, status: :complete) }

      expect(queries_for_preview).to eq(baseline)
    end
  end
end
