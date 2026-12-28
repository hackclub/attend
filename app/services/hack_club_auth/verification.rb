module HackClubAuth
  # Whether a person has verified their identity with Hack Club Auth, for
  # events that need it before a registration is submitted
  # (Event#identity_verification_required?).
  #
  # What Attend stored at their last sign-in goes stale: people verify after
  # signing in, and a review can take a while. So anyone not already known to
  # be verified is looked up with Hack Club Auth's public status check, by the
  # Hack Club account they signed in with. That needs no access token, so it
  # works the same for Attend's own form and an event's registration site.
  class Verification
    CHECK_URL = "https://auth.hackclub.com/api/external/check".freeze
    # Where someone verifies. It sends a person who already has to their status.
    VERIFY_URL = "https://auth.hackclub.com/verifications/new".freeze
    TIMEOUT = 5
    CACHE_FOR = 30.seconds

    # Hack Club Auth's answers, as the statuses shown here. "Over 18" is about
    # eligibility for other programs; they are who they say they are.
    STATUSES = {
      "verified_eligible" => "verified",
      "verified_but_over_18" => "verified",
      "pending" => "pending",
      "rejected" => "ineligible",
      "needs_submission" => "needs_submission",
      "not_found" => "needs_submission"
    }.freeze

    MESSAGES = {
      "needs_submission" => "Please verify your identity with Hack Club Auth before submitting.",
      "pending" => "Hack Club Auth is still reviewing your identity verification. You can submit once it's approved.",
      "ineligible" => "Hack Club Auth couldn't verify your identity. Check your Hack Club account for what to do next.",
      "unavailable" => "We couldn't check your identity verification with Hack Club Auth. Please try again in a moment."
    }.freeze

    def initialize(user)
      @user = user
    end

    # "verified", "needs_submission", "pending", "ineligible", or
    # "unavailable" when Hack Club Auth couldn't be asked. Pages may show an
    # answer up to CACHE_FOR old. `fresh` always asks, and remembers someone who
    # turns out to be verified; it's for submitting, as showing a page (a GET)
    # shouldn't write.
    def status(fresh: false)
      return "verified" if @user&.hca_verified?
      # Never signed in with Hack Club Auth, so there's nobody to look up.
      return "needs_submission" if @user&.hack_club_account_id.blank?

      status = Rails.cache.fetch("hack_club_auth/verification/#{@user.id}", expires_in: CACHE_FOR, force: fresh) { look_up }
      remember_verified if fresh && status == "verified"
      status
    end

    def self.message_for(status) = MESSAGES[status]

    private

    def look_up
      response = Faraday.get(CHECK_URL, { idv_id: @user.hack_club_account_id }) do |request|
        request.options.timeout = TIMEOUT
        request.options.open_timeout = TIMEOUT
      end
      return "unavailable" unless response.success?

      body = JSON.parse(response.body)
      STATUSES.fetch(body.is_a?(Hash) ? body["result"] : nil, "unavailable")
    rescue Faraday::Error, JSON::ParserError => e
      Rails.logger.warn("[HackClubAuth] Verification check failed: #{e.class}")
      "unavailable"
    end

    # As a sign-in would store it, so they aren't looked up again.
    def remember_verified
      @user.with_lock do
        @user.update(oidc_claims: (@user.oidc_claims || {}).merge("verification_status" => "verified"))
      end
    end
  end
end
