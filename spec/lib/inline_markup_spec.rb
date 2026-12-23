require "rails_helper"

RSpec.describe InlineMarkup do
  describe ".escape_within" do
    it "escapes and leaves short text whole" do
      expect(described_class.escape_within("Tom & <Jo>", 50)).to eq("Tom &amp; &lt;Jo&gt;")
    end

    it "keeps to the limit after escaping, without half an entity at the end" do
      (4..20).each do |limit|
        cut = described_class.escape_within("a&" * 20, limit)

        expect(cut.length).to be <= limit
        expect(cut.delete_suffix("...")).to match(/\A(a|&amp;)*\z/)
      end
    end
  end
end
