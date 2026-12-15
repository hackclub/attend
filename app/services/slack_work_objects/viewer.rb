module SlackWorkObjects
  # The Attend user behind a Slack user ID, for deciding what a Work Object
  # shows them and whose name goes on what they do from Slack.
  #
  # Only `verified_slack_id` counts: it's the Slack ID Hack Club Auth vouches
  # for. `slack_user_id` is a free-text profile field anyone can set to someone
  # else's ID, so trusting it would hand a safeguarding lead's access to
  # whoever typed their member ID in. When two Attend accounts carry the same
  # verified ID we can't say which one is acting, so that counts as unlinked.
  class Viewer
    attr_reader :slack_user_id

    def initialize(slack_user_id)
      @slack_user_id = slack_user_id.to_s.strip.upcase
    end

    def user
      return @user if defined?(@user)

      @user = if slack_user_id.match?(/\A[UW][A-Z0-9]+\z/)
        matches = User.where(verified_slack_id: slack_user_id).limit(2).to_a
        matches.first if matches.size == 1
      end
    end

    def linked?
      user.present?
    end

    def can_view?(report)
      linked? && IncidentReportPolicy.new(user, report).show?
    end

    def can_comment?(report)
      linked? && IncidentReportPolicy.new(user, report).comment?
    end

    # Where Slack sends someone it hasn't matched to an Attend account. The
    # page only checks and explains; it never links anything itself (see
    # SlackLinksController), so the token just carries which Slack user asked.
    def sign_in_url
      token = self.class.link_verifier.generate(slack_user_id, expires_in: 1.day, purpose: :slack_link)
      Rails.application.routes.url_helpers.slack_link_url(token: token, **IncidentLinks.url_options)
    end

    def self.slack_user_id_from_link_token(token)
      link_verifier.verified(token.to_s, purpose: :slack_link)
    end

    def self.link_verifier
      Rails.application.message_verifier("slack_work_object_link")
    end
  end
end
