require "rails_helper"

# An incident report posted to Slack as a Work Object: the side panel and its
# comments tab (events), and what people do in them (interactivity).
RSpec.describe "Slack Work Objects for incident reports", :slack_requests, type: :request do
  let(:admin_slack_id) { "U0FAKEADMIN1" }
  let(:staff_slack_id) { "U0FAKESTAFF2" }
  let(:stranger_slack_id) { "U0FAKENOONE3" }

  let!(:admin) do
    create(:user, name: "Robin Example", global_role: "global_admin", incident_reports_access: true, oidc_claims: { "slack_id" => admin_slack_id })
  end
  let!(:staff) { create(:user, name: "Kit Example", oidc_claims: { "slack_id" => staff_slack_id }) }
  let(:report) { create(:incident_report, priority: "s1", slack_channel_id: "C0FAKECHAN", slack_message_ts: "1700000000.000100", slack_work_object: true) }
  let(:external_ref) { { id: report.id, type: "incident_report" } }

  before do
    stub_request(:post, %r{\Ahttps://slack\.com/api/entity\.}).to_return(
      status: 200, body: { ok: true }.to_json, headers: { "Content-Type" => "application/json" }
    )
  end

  def details_event(user:, ref: external_ref)
    { type: "entity_details_requested", user: user, external_ref: ref, trigger_id: "1234.5678.fake",
      channel: "C0FAKECHAN", message_ts: "1700000000.000100", entity_url: "https://attend.example.test" }
  end

  def comments_event(user:, cursor: nil, limit: nil)
    { type: "entity_comments_requested", user: user, external_ref: external_ref, trigger_id: "1234.5678.fake",
      cursor: cursor, limit: limit }.compact
  end

  describe "signature check" do
    it "refuses an event signed with the wrong secret" do
      post_slack_event(details_event(user: admin_slack_id), secret: "not-the-secret")

      expect(response).to have_http_status(:unauthorized)
      expect(a_request(:post, %r{slack\.com/api/})).not_to have_been_made
    end

    it "refuses an interaction signed with the wrong secret" do
      post_slack_interaction({ type: "view_submission" }, secret: "not-the-secret")

      expect(response).to have_http_status(:unauthorized)
    end

    it "refuses an old request" do
      post_slack_event(details_event(user: admin_slack_id), timestamp: 10.minutes.ago.to_i)

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "request logging" do
    it "keeps an interaction's payload, which carries the comment text, out of the log" do
      filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)

      expect(filter.filter("payload" => { text: "something private" }.to_json)).to eq("payload" => "[FILTERED]")
    end
  end

  describe "opening the side panel" do
    it "shows a global admin the whole report and logs the view" do
      expect {
        post_slack_event(details_event(user: admin_slack_id))
      }.to have_enqueued_job(AuditViewJob).with(hash_including(record_id: report.id, actor_user_id: admin.id))

      expect(response).to have_http_status(:ok)
      body = slack_call_body("entity.presentDetails")
      expect(body["trigger_id"]).to eq("1234.5678.fake")
      payload = body.dig("metadata", "entity_payload")
      values = payload["custom_fields"].to_h { |field| [ field["key"], field["value"] ] }
      expect(values).to include("reporter" => a_string_including(report.reporter_name),
        "reporter_email" => report.reporter_email, "reporter_phone" => report.reporter_phone,
        "summary" => report.summary, "details" => report.details)
      expect(payload.dig("fields", "status", "edit", "enabled")).to be(true)
      expect(payload.dig("fields", "status", "edit", "select", "static_options").map { |o| o["value"] })
        .to eq(%w[open in_review resolved])
    end

    it "asks someone with no Attend account behind their Slack ID to sign in" do
      post_slack_event(details_event(user: stranger_slack_id))

      body = slack_call_body("entity.presentDetails")
      expect(body).not_to have_key("metadata")
      expect(body["user_auth_required"]).to be(true)
      expect(body["user_auth_url"]).to include("/slack/link?token=")
      token = Rack::Utils.parse_query(URI(body["user_auth_url"]).query)["token"]
      expect(SlackWorkObjects::Viewer.slack_user_id_from_link_token(token)).to eq(stranger_slack_id)
    end

    it "doesn't trust a Slack ID someone typed into their profile" do
      create(:user, name: "Sam Example", global_role: "global_admin", incident_reports_access: true, slack_user_id: stranger_slack_id)

      post_slack_event(details_event(user: stranger_slack_id))

      body = slack_call_body("entity.presentDetails")
      expect(body).not_to have_key("metadata")
      expect(body["user_auth_required"]).to be(true)
    end

    it "treats a Slack ID that two Attend accounts claim as unlinked" do
      create(:user, name: "Jo Example", oidc_claims: { "slack_id" => admin_slack_id })

      post_slack_event(details_event(user: admin_slack_id))

      body = slack_call_body("entity.presentDetails")
      expect(body).not_to have_key("metadata")
      expect(body["user_auth_required"]).to be(true)
    end

    it "refuses a linked account that can't read reports to HQ" do
      expect {
        post_slack_event(details_event(user: staff_slack_id))
      }.not_to have_enqueued_job(AuditViewJob)

      body = slack_call_body("entity.presentDetails")
      expect(body).not_to have_key("metadata")
      expect(body["error"]).to eq("status" => "restricted")
    end

    it "says not found for a report that isn't there" do
      post_slack_event(details_event(user: admin_slack_id, ref: { id: SecureRandom.uuid, type: "incident_report" }))

      expect(slack_call_body("entity.presentDetails")["error"]).to eq("status" => "not_found")
    end

    it "ignores Slack's retries" do
      post_slack_event(details_event(user: admin_slack_id), headers: { "X-Slack-Retry-Num" => "1" })

      expect(response).to have_http_status(:ok)
      expect(a_request(:post, %r{slack\.com/api/})).not_to have_been_made
    end

    it "still answers Slack when the Slack call fails" do
      stub_request(:post, "https://slack.com/api/entity.presentDetails")
        .to_return(status: 200, body: { ok: false, error: "invalid_trigger" }.to_json)

      post_slack_event(details_event(user: admin_slack_id))

      expect(response).to have_http_status(:ok)
    end
  end

  describe "the comments tab" do
    before do
      report.comments.create!(user: admin, body: "First look", created_at: 2.hours.ago)
      report.comments.create!(user: nil, source: "phone", body: "Acknowledged by phone", created_at: 1.hour.ago)
    end

    it "lists the report's comments, oldest first, for a global admin" do
      post_slack_event(comments_event(user: admin_slack_id))

      body = slack_call_body("entity.presentComments")
      expect(body["can_post_comment"]).to be(true)
      expect(body["comments"].map { |c| c.dig("comment", "value") }).to eq([ "First look", "Acknowledged by phone" ])
      expect(body["comments"].first["sender"]).to eq("user_id" => admin_slack_id)
      expect(body["comments"].second["sender"]).to eq("text" => "Emergency phone line")
      expect(body["comments"]).to all(include("can_edit" => false, "can_delete" => false, "can_reply" => false))
      expect(body).not_to have_key("cursor")
    end

    # Slack answers invalid_arguments to a comment whose ID is a full UUID.
    it "gives each comment a short ID that isn't the full UUID" do
      post_slack_event(comments_event(user: admin_slack_id))

      ids = slack_call_body("entity.presentComments")["comments"].map { |c| c["id"] }
      expect(ids).to all(match(/\A\h{16}\z/))
      expect(ids.uniq.size).to eq(2)
      expect(ids).not_to include(*report.comments.pluck(:id))
    end

    it "pages with a cursor" do
      post_slack_event(comments_event(user: admin_slack_id, limit: 1))
      first_page = slack_call_body("entity.presentComments")
      expect(first_page["comments"].size).to eq(1)
      expect(first_page["cursor"]).to eq("1")

      post_slack_event(comments_event(user: admin_slack_id, limit: 1, cursor: "1"))
      second_page = slack_call_body("entity.presentComments")
      expect(second_page["comments"].map { |c| c.dig("comment", "value") }).to eq([ "Acknowledged by phone" ])
      expect(second_page).not_to have_key("cursor")
    end

    it "shows no comments to a linked account that can't read the report" do
      post_slack_event(comments_event(user: staff_slack_id))

      body = slack_call_body("entity.presentComments")
      expect(body["comments"]).to eq([])
      expect(body["can_post_comment"]).to be(false)
    end

    it "asks an unlinked viewer to sign in" do
      post_slack_event(comments_event(user: stranger_slack_id))

      body = slack_call_body("entity.presentComments")
      expect(body["comments"]).to eq([])
      expect(body["user_auth_required"]).to be(true)
    end
  end

  describe "posting a comment from Slack" do
    def comment_payload(user:, text: "Called the venue", callback_id: "work-object-post-comment")
      {
        type: "view_submission",
        trigger_id: "9999.0000.fake",
        user: { id: user },
        view: {
          type: "entity_comment",
          callback_id: callback_id,
          external_ref: external_ref,
          state: {
            values: {
              comment_input_block: {
                comment_input_action: {
                  type: "rich_text_input",
                  rich_text_value: {
                    type: "rich_text",
                    elements: [ { type: "rich_text_section", elements: [ { type: "text", text: text } ] } ]
                  }
                }
              }
            }
          }
        }
      }
    end

    it "adds the comment as the linked admin and mirrors it to the thread" do
      expect {
        post_slack_interaction(comment_payload(user: admin_slack_id))
      }.to change { report.comments.count }.by(1)
        .and change { AuditLog.where(action: "create", actor: admin).count }.by(1)
        .and have_enqueued_job(SendIncidentReportCommentToSlackJob)
        .and have_enqueued_job(SendIncidentReportToSlackJob).with(report.id)

      expect(response).to have_http_status(:ok)
      comment = report.comments.last
      expect(comment).to have_attributes(body: "Called the venue", user: admin, source: "slack", slack_user_id: admin_slack_id)
      ack = slack_call_body("entity.acknowledgeCommentAction")
      expect(ack.dig("comment", "id")).to eq(SlackWorkObjects::IncidentReportEntity.comment_ref(comment))
      expect(ack.dig("comment", "sender")).to eq("user_id" => admin_slack_id)
    end

    # Slack calls it a failure after 3 seconds, so Puma's after_reply hook
    # does the saving and the acknowledgement once the 200 is out.
    it "replies before saving, then saves and acknowledges after the reply" do
      hooks = []

      expect {
        post_slack_interaction(comment_payload(user: admin_slack_id), env: { "rack.after_reply" => hooks })
      }.not_to change { report.comments.count }

      expect(response).to have_http_status(:ok)
      expect(a_request(:post, "https://slack.com/api/entity.acknowledgeCommentAction")).not_to have_been_made
      expect(hooks.size).to eq(1)

      expect { hooks.each(&:call) }.to change { report.comments.count }.by(1)
      expect(slack_call_body("entity.acknowledgeCommentAction").dig("comment", "comment", "value")).to eq("Called the venue")
    end

    it "logs a failed acknowledgement after the reply rather than raising it" do
      stub_request(:post, "https://slack.com/api/entity.acknowledgeCommentAction")
        .to_return(status: 200, body: { ok: false, error: "invalid_trigger_id" }.to_json)
      hooks = []
      post_slack_interaction(comment_payload(user: admin_slack_id), env: { "rack.after_reply" => hooks })

      expect(Rails.logger).to receive(:error).with(/acknowledgeCommentAction failed: invalid_trigger_id/)
      expect { hooks.each(&:call) }.not_to raise_error
    end

    it "confirms a resubmitted comment as the one already saved" do
      post_slack_interaction(comment_payload(user: admin_slack_id))
      first = report.comments.last

      expect {
        post_slack_interaction(comment_payload(user: admin_slack_id).merge(trigger_id: "9999.0001.fake"))
      }.to not_change { report.comments.count }
        .and not_have_enqueued_job(SendIncidentReportCommentToSlackJob)

      ack = slack_call_body("entity.acknowledgeCommentAction")
      expect(ack["trigger_id"]).to eq("9999.0001.fake")
      expect(ack.dig("comment", "id")).to eq(SlackWorkObjects::IncidentReportEntity.comment_ref(first))
    end

    it "saves the same text again once the resubmit window has passed" do
      post_slack_interaction(comment_payload(user: admin_slack_id))
      report.comments.last.update_columns(created_at: (SlackWorkObjects::IncidentReportInteraction::RESUBMIT_WINDOW + 1.minute).ago)

      expect {
        post_slack_interaction(comment_payload(user: admin_slack_id))
      }.to change { report.comments.count }.by(1)
    end

    it "refuses a linked account that can't comment" do
      expect {
        post_slack_interaction(comment_payload(user: staff_slack_id))
      }.not_to change { IncidentReportComment.count }

      expect(slack_call_body("entity.acknowledgeCommentAction")["error"]).to include("global admins")
    end

    it "refuses an unlinked Slack user" do
      expect {
        post_slack_interaction(comment_payload(user: stranger_slack_id))
      }.not_to change { IncidentReportComment.count }

      expect(slack_call_body("entity.acknowledgeCommentAction")["error"]).to include("Sign in")
    end

    it "refuses an edit, which Attend doesn't have" do
      expect {
        post_slack_interaction(comment_payload(user: admin_slack_id, callback_id: "work-object-edit-comment"))
      }.not_to change { IncidentReportComment.count }

      expect(slack_call_body("entity.acknowledgeCommentAction")["error"]).to include("can't be edited")
    end

    it "refuses an empty comment" do
      expect {
        post_slack_interaction(comment_payload(user: admin_slack_id, text: "   "))
      }.not_to change { IncidentReportComment.count }

      expect(slack_call_body("entity.acknowledgeCommentAction")["error"]).to be_present
    end
  end

  describe "changing the status from the side panel" do
    def edit_payload(user:, status:)
      {
        type: "view_submission",
        trigger_id: "9999.0000.fake",
        user: { id: user },
        view: {
          type: "entity_detail",
          callback_id: "work-object-edit",
          external_ref: external_ref,
          state: { values: { status: { "status.input" => { type: "static_select", selected_option: { value: status } } } } }
        }
      }
    end

    it "changes it as the linked admin, the same way the report page does" do
      expect {
        post_slack_interaction(edit_payload(user: admin_slack_id, status: "in_review"))
      }.to change { report.reload.status }.from("open").to("in_review")
        .and change { AuditLog.where(action: "update", actor: admin).count }.by(1)
        .and have_enqueued_job(SendIncidentReportToSlackJob).with(report.id)
        .and have_enqueued_job(SendIncidentReportCommentToSlackJob)

      expect(response).to have_http_status(:ok)
      expect(report.comments.last).to have_attributes(new_status: "in_review", user: admin, source: "slack")
      body = slack_call_body("entity.presentDetails")
      expect(body.dig("metadata", "entity_payload", "fields", "status", "value")).to eq("In review")
    end

    it "changes it after the reply" do
      hooks = []
      post_slack_interaction(edit_payload(user: admin_slack_id, status: "resolved"), env: { "rack.after_reply" => hooks })

      expect(response).to have_http_status(:ok)
      expect(report.reload.status).to eq("open")

      hooks.each(&:call)
      expect(report.reload.status).to eq("resolved")
      expect(slack_call_body("entity.presentDetails").dig("metadata", "entity_payload", "fields", "status", "value")).to eq("Resolved")
    end

    it "rejects a status that doesn't exist" do
      expect {
        post_slack_interaction(edit_payload(user: admin_slack_id, status: "deleted"))
      }.not_to change { IncidentReportComment.count }

      expect(response.parsed_body).to include("response_action" => "errors")
      expect(report.reload.status).to eq("open")
    end

    it "rejects a linked account that can't change it" do
      expect {
        post_slack_interaction(edit_payload(user: staff_slack_id, status: "resolved"))
      }.not_to change { IncidentReportComment.count }

      expect(response.parsed_body).to include("response_action" => "errors")
      expect(report.reload.status).to eq("open")
      expect(a_request(:post, "https://slack.com/api/entity.presentDetails")).not_to have_been_made
    end

    it "rejects an unlinked Slack user" do
      post_slack_interaction(edit_payload(user: stranger_slack_id, status: "resolved"))

      expect(response.parsed_body).to include("response_action" => "errors")
      expect(report.reload.status).to eq("open")
    end
  end
end
