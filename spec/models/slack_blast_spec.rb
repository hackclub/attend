require "rails_helper"

RSpec.describe SlackBlast, type: :model do
  it "needs a message" do
    blast = build(:slack_blast, message: "")

    expect(blast).not_to be_valid
    expect(blast.errors[:message]).to include("can't be blank")
  end

  describe "#message_as_slack" do
    def as_slack(html) = build(:slack_blast, message: html).message_as_slack

    it "turns inline formatting into Slack's markup" do
      expect(as_slack("<p><strong>Bold</strong>, <em>italic</em>, <s>struck</s> and <code>code</code></p>"))
        .to eq("*Bold*, _italic_, ~struck~ and `code`")
    end

    it "keeps a link's target alongside its text" do
      expect(as_slack('<p>See <a href="https://example.com/schedule">the schedule</a></p>'))
        .to eq("See <https://example.com/schedule|the schedule>")
    end

    it "writes lists out as bullets and numbers" do
      expect(as_slack("<ul><li>One</li><li>Two</li></ul><ol><li>First</li><li>Second</li></ol>"))
        .to eq("• One\n• Two\n\n1. First\n2. Second")
    end

    it "is empty for an empty message" do
      expect(as_slack("")).to eq("")
    end
  end

  describe "#message_as_html" do
    it "drops markup outside the allowed tags" do
      blast = build(:slack_blast, message: '<p onclick="x()">Hi <script>alert(1)</script><strong>there</strong></p>')

      expect(blast.message_as_html).to include("<strong>there</strong>")
      expect(blast.message_as_html).not_to include("<script", "onclick")
    end
  end

  describe "#screening_text" do
    it "is the visible text followed by every link target" do
      blast = build(:slack_blast, message: '<p>Sign  up <a href="https://example.com/a">here</a></p>')

      expect(blast.screening_text).to eq("Sign up here\nhttps://example.com/a")
    end
  end

  describe "#update_counts!" do
    it "counts its sent and failed recipients" do
      blast = create(:slack_blast)
      create(:slack_blast_recipient, slack_blast: blast, status: :sent)
      create(:slack_blast_recipient, slack_blast: blast, status: :failed)
      create(:slack_blast_recipient, slack_blast: blast)

      blast.update_counts!

      expect(blast.reload).to have_attributes(sent_count: 1, failed_count: 1)
    end
  end
end
