# A letter's text, line by line from the top, without the 72pt watermark,
# whose rotated letters would otherwise land between lines of the body.
#
# The watermark also splits the body's text into separate runs wherever one
# of its letters overlaps a line ("Burlingto", "n, Unite", "d States."), so
# each line is rebuilt from its runs by position: same baseline, left to
# right, with a space only where there is a real gap between two runs.
module LetterPdfText
  WATERMARK_MIN_FONT_SIZE = 20
  # A word space in the letter's 9-11pt body is ~2.5-3pt wide; a run split
  # mid-word has no gap at all.
  WORD_GAP = 1.5

  def letter_text(pdf)
    PDF::Reader.new(StringIO.new(pdf)).pages.flat_map do |page|
      runs = page.runs(merge: true).reject { |run| run.font_size > WATERMARK_MIN_FONT_SIZE }
      runs.group_by { |run| run.y.round }.sort_by { |y, _| -y }.map { |_, line| join_line(line.sort_by(&:x)) }
    end.join(" ").squish
  end

  private

  def join_line(runs)
    runs.each_cons(2).reduce(runs.first.text.dup) do |text, (previous, run)|
      text << " " if run.x - previous.endx > WORD_GAP
      text << run.text
    end
  end
end

RSpec.configure do |config|
  config.include LetterPdfText
end
