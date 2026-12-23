require "rails_helper"

RSpec.describe SlackRichText do
  def section(*elements) = { "type" => "rich_text_section", "elements" => elements }
  def text(value, style = nil) = { "type" => "text", "text" => value, "style" => style }.compact

  it "joins sections into plain text and keeps mentions in Slack's own form" do
    value = {
      "type" => "rich_text",
      "elements" => [
        section(text("Spoke to "), { "type" => "user", "user_id" => "U0FAKEUSER1" }, text(" about it.\n")),
        section(text("Ran "), text("the check", { "code" => true }), text(" again "), { "type" => "emoji", "name" => "white_check_mark", "unicode" => "2705" })
      ]
    }

    expect(described_class.to_markdown(value)).to eq("Spoke to <@U0FAKEUSER1> about it.\nRan `the check` again ✅")
  end

  it "keeps links and lists readable" do
    value = {
      "type" => "rich_text",
      "elements" => [
        { "type" => "rich_text_list", "style" => "ordered", "elements" => [
          section(text("Call the venue")),
          section({ "type" => "link", "url" => "https://example.com/notes", "text" => "notes" })
        ] }
      ]
    }

    expect(described_class.to_markdown(value)).to eq("1. Call the venue\n2. [notes](https://example.com/notes)")
  end

  it "is empty for anything that isn't rich text" do
    expect(described_class.to_markdown(nil)).to eq("")
    expect(described_class.to_markdown("plain")).to eq("")
  end
end
