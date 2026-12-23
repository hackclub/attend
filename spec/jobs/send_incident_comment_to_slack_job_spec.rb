require "rails_helper"

RSpec.describe SendIncidentCommentToSlackJob do
  let(:incident) { create(:incident, slack_message_ts: "1700000000.000100") }
  let(:slack) { instance_double(SlackService, send_to_channel: true) }

  before { allow(SlackService).to receive(:new).and_return(slack) }

  it "posts the comment as typed, not as Slack links or mentions" do
    comment = incident.comments.create!(user: create(:user), body: "<!here> look")

    described_class.perform_now(comment.id)

    expect(slack).to have_received(:send_to_channel)
      .with(hash_including(thread_ts: "1700000000.000100", text: a_string_including("&lt;!here&gt; look")))
  end
end
