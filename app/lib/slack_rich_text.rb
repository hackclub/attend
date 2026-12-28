# Turns a Slack rich_text value (what a rich text input submits) into plain
# text with light markdown, for storing as a comment body. Mentions stay in
# Slack's <@U123> form so they still resolve when the comment is posted back
# into a Slack thread. Inline styling other than code is dropped.
module SlackRichText
  module_function

  def to_markdown(rich_text)
    return "" unless rich_text.is_a?(Hash)

    Array(rich_text["elements"]).map { |element| block(element) }.join.rstrip
  end

  def block(element)
    case element["type"]
    when "rich_text_section"
      inline(element["elements"])
    when "rich_text_list"
      list(element)
    when "rich_text_quote"
      "#{inline(element["elements"]).lines.map { |line| "> #{line}" }.join}\n"
    when "rich_text_preformatted"
      "```\n#{inline(element["elements"])}\n```\n"
    else
      ""
    end
  end

  def list(element)
    indent = "  " * element["indent"].to_i
    start = element["offset"].to_i
    items = Array(element["elements"]).each_with_index.map do |item, index|
      marker = element["style"] == "ordered" ? "#{start + index + 1}." : "-"
      "#{indent}#{marker} #{inline(item["elements"])}"
    end
    "#{items.join("\n")}\n"
  end

  def inline(elements)
    Array(elements).map { |element| inline_element(element) }.join
  end

  def inline_element(element)
    case element["type"]
    when "text"
      text = element["text"].to_s
      element.dig("style", "code") ? "`#{text}`" : text
    when "link"
      label = element["text"].to_s
      label.present? ? "[#{label}](#{element["url"]})" : element["url"].to_s
    when "user" then "<@#{element["user_id"]}>"
    when "usergroup" then "<!subteam^#{element["usergroup_id"]}>"
    when "channel" then "<##{element["channel_id"]}>"
    when "broadcast" then "@#{element["range"]}"
    when "emoji" then emoji(element)
    when "date" then element["fallback"].to_s
    else element["text"].to_s
    end
  end

  def emoji(element)
    codepoints = element["unicode"].to_s.split("-").map { |hex| hex.to_i(16) }
    codepoints.any?(&:positive?) ? codepoints.pack("U*") : ":#{element["name"]}:"
  end
end
