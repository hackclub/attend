require "rails_helper"

RSpec.describe SpreadsheetCell do
  it "marks text a spreadsheet would read as a formula as text" do
    [ "=1+1", "+vegan", "-none", "@home", "\tindented", "\rreturn" ].each do |text|
      expect(described_class.escape(text)).to eq("'#{text}")
    end
  end

  it "leaves ordinary text, phone numbers, numbers and blanks alone" do
    [ "Vegan = yes", "O'Example", "+15555550100", -5, 1.5, nil, "" ].each do |value|
      expect(described_class.escape(value)).to eq(value)
    end
  end
end
