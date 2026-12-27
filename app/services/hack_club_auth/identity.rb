module HackClubAuth
  # Who a Hack Club Auth access token belongs to, asked of Hack Club Auth.
  #
  # An event's own registration site signs people in with its own Hack Club
  # Auth client, and hands Attend the access token to say who is registering
  # (Api::V1::RegistrationSessionsController). Attend never takes the site's
  # word for the person: it asks Hack Club Auth with the token.
  class Identity
    ME_URL = "https://auth.hackclub.com/api/v1/me".freeze
    TIMEOUT = 8

    class Unavailable < StandardError; end

    attr_reader :id, :email, :first_name, :last_name

    # nil when the token isn't one Hack Club Auth accepts. Raises Unavailable
    # when Hack Club Auth couldn't be asked, which is not the same thing.
    def self.fetch(access_token)
      return nil if access_token.blank?

      response = Faraday.get(ME_URL) do |request|
        request.headers["Authorization"] = "Bearer #{access_token}"
        request.options.timeout = TIMEOUT
        request.options.open_timeout = TIMEOUT
      end

      return nil if [ 401, 403 ].include?(response.status)
      raise Unavailable, "Hack Club Auth answered #{response.status}" unless response.success?

      identity = JSON.parse(response.body)["identity"]
      return nil unless identity.is_a?(Hash) && identity["id"].present?

      new(identity)
    rescue Faraday::Error, JSON::ParserError => e
      raise Unavailable, e.message
    end

    def initialize(identity)
      @id = identity["id"].to_s
      # users.email is stored downcased; the identity's address may not be.
      @email = identity["primary_email"].to_s.strip.downcase.presence
      @first_name = identity["first_name"].to_s.strip.presence
      @last_name = identity["last_name"].to_s.strip.presence
    end

    def name
      [ first_name, last_name ].compact.join(" ").presence
    end

    # The Attend account for this identity, made if this is their first time.
    # Raises User::HackClubAccountMismatch when the address already belongs
    # to an account another Hack Club account signs in to.
    def find_or_create_user!
      user = User.find_for_hack_club_account(id, email)

      if user
        user.update(hack_club_account_id: id) if user.hack_club_account_id.blank?
        return user
      end

      User.create!(hack_club_account_id: id, email: email, name: name || email&.split("@")&.first)
    rescue ActiveRecord::RecordNotUnique, ActiveRecord::RecordInvalid => e
      # Two first sign-ins at once: the loser takes the winner's row.
      User.find_for_hack_club_account(id, email) || raise(e)
    end
  end
end
