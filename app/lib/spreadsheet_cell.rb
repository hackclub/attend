# Text for one cell of a CSV that people open in a spreadsheet program. A cell
# starting with one of these characters can be read as a formula, and much of
# what we export was typed by participants and guardians. A leading apostrophe
# makes the program treat it as text.
module SpreadsheetCell
  FORMULA_START = /\A[=+\-@\t\r\n＝＋－＠]/
  # Phone numbers are stored in this form, and one holds nothing but digits.
  PHONE_NUMBER = /\A\+[1-9]\d{6,14}\z/

  def self.escape(value)
    return value unless value.is_a?(String)
    return value if value.match?(PHONE_NUMBER) || !value.match?(FORMULA_START)

    "'#{value}"
  end
end
