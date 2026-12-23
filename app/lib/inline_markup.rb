# Escapes the three characters that act as markup in Prawn's inline format
# and in Slack message text, so a value a person typed shows as written.
module InlineMarkup
  def self.escape(value)
    value.to_s.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;")
  end

  # escape, cut to `limit` characters as Slack counts them (3,000 in a block's
  # text, 2,000 in a field; over that it refuses the whole message), without
  # leaving half an entity at the end.
  def self.escape_within(value, limit)
    escaped = escape(value)
    return escaped if escaped.length <= limit

    "#{escaped[0, limit - 3].sub(/&[a-z]*\z/, "")}..."
  end
end
