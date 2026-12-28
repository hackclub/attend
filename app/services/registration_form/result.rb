module RegistrationForm
  # What saving one part of a registration came to.
  #
  # errors are { field:, message: } pairs. `field` names the input the message
  # is about where there is one (the web wizard ignores it and shows the
  # messages; the API hands it to whoever is drawing the form). `code` is a
  # stable name for the failures a caller has to branch on.
  class Result
    attr_reader :errors, :code, :data

    def self.success(**data) = new(errors: [], data: data)

    def self.failure(*messages, code: nil, field: nil, **data)
      new(errors: messages.flatten.map { |message| { field: field, message: message } }, code: code, data: data)
    end

    def self.from_errors(errors, code: nil, **data)
      new(errors: errors, code: code, data: data)
    end

    def initialize(errors:, code: nil, data: {})
      @errors = errors
      @code = code
      @data = data
    end

    def ok? = errors.empty? && code.nil?

    def messages = errors.map { |error| error[:message] }

    # As the wizard shows several problems at once.
    def message = messages.join(". ")

    def [](key) = data[key]
  end
end
