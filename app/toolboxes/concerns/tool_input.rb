# Reading a write tool's params: what the caller passed, checked before it
# reaches a model.
#
# Rails quietly turns a date it can't read into nil, any text but a few words
# into true, and a time the clocks skip into an hour later. An agent needs
# telling instead: a typo must never blank a date or let a child leave alone.
module ToolInput
  extend ActiveSupport::Concern

  LOCAL_TIME = /\A\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2})?\z/
  OFFSET_TIME = /\A\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}(:\d{2}(\.\d+)?)? ?(Z|[+-]\d{2}:?\d{2})\z/i

  BOOLEANS = { true => true, false => false, "true" => true, "false" => false }.freeze

  private

  # Only the params the caller sent. Many clients send null for one they left
  # out, so null counts as absent; an empty string is how a value is cleared.
  def passed(*names, from: params)
    names.to_h { |name| [ name, from[name] ] }.compact
  end

  # Turns every boolean column of the model among these into a real true or
  # false. Some clients send them as text.
  def check_booleans!(attributes, model)
    attributes.each_key do |name|
      attributes[name] = read_boolean!(name, attributes[name]) if model.type_for_attribute(name).type == :boolean
    end
  end

  # nil when it wasn't passed.
  def read_boolean!(name, value)
    return if value.nil?

    BOOLEANS.fetch(value) { halt error: "#{name} must be true or false, not #{value.inspect}." }
  end

  def check_position!(attributes, name)
    return unless attributes.key?(name)
    return if attributes[name].to_s.match?(/\A\d{1,4}\z/)

    halt error: "#{name} must be a whole number from 0."
  end

  def require_changes!(attributes)
    halt error: "Nothing to change: pass at least one field." if attributes.empty?
  end

  def check_choice!(attributes, name, choices)
    value = attributes[name]
    return if value.blank? || choices.map(&:to_s).include?(value.to_s)

    halt error: "#{name} must be one of #{choices.to_sentence(two_words_connector: ' or ', last_word_connector: ' or ')}."
  end

  def check_date!(attributes, name)
    value = attributes[name]
    return if value.blank?

    halt error: "#{name} must be a real date, as YYYY-MM-DD." unless parse_date(value)
  end

  def parse_date(value)
    Date.strptime(value.to_s, "%Y-%m-%d") if value.to_s.match?(/\A\d{4}-\d{2}-\d{2}\z/)
  rescue Date::Error
    nil
  end

  # A date alone is refused rather than read as midnight.
  def check_time!(attributes, name)
    value = attributes[name].to_s
    return if value.blank?

    halt error: "#{name} must be a real date and time, as YYYY-MM-DDTHH:MM (local) or with an offset." unless readable_time?(value)
  end

  def readable_time?(value)
    return false unless value.match?(LOCAL_TIME) || value.match?(OFFSET_TIME)

    DateTime.parse(value).present?
  rescue Date::Error
    false
  end

  # When the clocks change, a local time can be skipped or come round twice.
  # Rails would pick a moment, so ask instead. A time with an offset is exact.
  def check_local_time!(name, value, zone)
    return unless zone && value.to_s.match?(LOCAL_TIME)

    periods = zone.tzinfo.periods_for_local(DateTime.parse(value.to_s).to_time.utc)
    return if periods.one?

    if periods.empty?
      halt error: "#{name} #{value} doesn't exist in #{zone.tzinfo.name}: the clocks go forward past it. Check it against the ticket."
    end

    offsets = periods.map { |period| ActiveSupport::TimeZone.seconds_to_utc_offset(period.observed_utc_offset) }
    halt error: "#{name} #{value} happens twice in #{zone.tzinfo.name}, when the clocks go back. Pass it with the offset: " \
                "#{offsets.map { |offset| "#{value}#{offset}" }.join(" or ")}."
  end
end
