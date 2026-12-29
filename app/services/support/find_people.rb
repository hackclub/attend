module Support
  # Everyone a support ticket may be about: the participants, guardians and
  # event admins behind the email addresses, Slack IDs and registration links
  # in it. Looks across all events, so it's for global admins only.
  class FindPeople
    MAX_IDENTIFIERS = 25
    MAX_PEOPLE = 25

    # `person` is a Participant, a Guardian or, for someone who runs events, a
    # User. `matched_by` lists the identifiers that led to them, as given.
    Match = Data.define(:person, :matched_by)

    UUID = /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/

    def self.call(...) = new(...).call

    def initialize(emails: [], slack_ids: [], registration_ids: [])
      @emails = clean(emails) { |email| EmailAddress.normalize(email) }
      @slack_ids = clean(slack_ids) { |id| id.strip.upcase }
      @registration_ids = clean(registration_ids) { |id| id.strip.downcase }.grep(UUID)
    end

    def call
      @matches = Hash.new { |hash, person| hash[person] = Set.new }

      match_records
      match_accounts
      match_registrations

      @matches.first(MAX_PEOPLE).map { |person, matched_by| Match.new(person: person, matched_by: matched_by.to_a) }
    end

    private

    attr_reader :emails, :slack_ids, :registration_ids

    def clean(values)
      Array(values).grep(String).map { |value| yield value }.compact_blank.uniq.first(MAX_IDENTIFIERS)
    end

    def match_records
      return if emails.empty?

      [ Participant, Guardian ].each do |model|
        model.where(email: emails).order(:created_at).limit(MAX_PEOPLE).each { |record| add(record, record.email) }
      end
    end

    # Someone can sign in with another address than the one an event has. For
    # Slack IDs only the one Hack Club Auth verified counts: the ones on a
    # participant or a registration are typed by people, so a stranger could
    # get someone else's details put next to their own question.
    def match_accounts
      accounts = User.where("LOWER(users.email) IN (?)", emails).or(User.where(verified_slack_id: slack_ids))

      accounts.order(:created_at).limit(MAX_PEOPLE).each do |user|
        found = [ user.email.to_s.downcase ] & emails
        found += [ user.verified_slack_id ] & slack_ids

        owned_records(user).each { |record| found.each { |identifier| add(record, identifier) } }
        found.each { |identifier| add(user, identifier) } if Event.admin_help_events_for(user).exists?
      end
    end

    def owned_records(user)
      Participant.where(user_id: user.id).order(:created_at).to_a + Guardian.where(user_id: user.id).order(:created_at).to_a
    end

    def match_registrations
      ParticipantEvent.where(id: registration_ids).includes(:participant).each do |registration|
        add(registration.participant, registration.id)
      end
    end

    def add(person, identifier)
      @matches[person] << identifier
    end
  end
end
