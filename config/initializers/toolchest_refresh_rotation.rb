# Notice when an MCP refresh token is used twice.
#
# Toolchest swaps a refresh token for a new pair each time it is used, but a
# used one turning up again was simply refused. Two holders of the same token
# means one of them copied it, and whichever refreshed first kept a working
# connection for as long as it liked. So tokens carry the id of the approval
# they descend from (family_id), and a second use ends every token in the
# family: the app has to go back through the consent screen.
#
# A second use within REUSE_LEEWAY of the first is only refused. That is a
# client that fired two refreshes at once, not a copy.
#
# Tokens from before family_id existed get one the next time they refresh.
module ToolchestRefreshRotation
  REUSE_LEEWAY = 30.seconds

  module Token
    extend ActiveSupport::Concern

    included do
      before_create { self.family_id ||= SecureRandom.uuid }
    end

    class_methods do
      def end_family_of_reused(raw_refresh, mount_key:)
        return unless raw_refresh.is_a?(String) && raw_refresh.present?

        used = find_by(refresh_token: Digest::SHA256.hexdigest(raw_refresh), mount_key: mount_key)
        return unless used&.family_id && used.revoked_at && used.revoked_at < REUSE_LEEWAY.ago

        ended = where(family_id: used.family_id, revoked_at: nil).update_all(revoked_at: Time.current)
        return if ended.zero?

        Rails.logger.warn("[mcp] refresh token reused; ended the connection: application=#{used.application_id} user=#{used.resource_owner_id}")
      end
    end

    # True only for the one caller that gets to use this token.
    def use_up!
      self.family_id ||= SecureRandom.uuid
      self.class.where(id: id, revoked_at: nil).update_all(revoked_at: Time.current, family_id: family_id).positive?
    end
  end

  module TokensController
    private

    def handle_refresh_token
      tokens = Toolchest::OauthAccessToken
      old_token = tokens.find_by_refresh_token(params[:refresh_token], mount_key: mount_key)

      token = tokens.transaction do
        next unless old_token&.use_up!

        tokens.where(family_id: old_token.family_id).create_for(
          application: old_token.application,
          resource_owner_id: old_token.resource_owner_id,
          scopes: old_token.scopes,
          mount_key: old_token.mount_key,
          expires_in: toolchest_config.access_token_expires_in
        )
      end
      return render json: token_response(token) if token

      tokens.end_family_of_reused(params[:refresh_token], mount_key: mount_key)
      error_response("invalid_grant", "Refresh token invalid or expired")
    end
  end
end

Rails.application.config.to_prepare do
  unless Toolchest::OauthAccessToken < ToolchestRefreshRotation::Token
    Toolchest::OauthAccessToken.include(ToolchestRefreshRotation::Token)
  end
  unless Toolchest::Oauth::TokensController < ToolchestRefreshRotation::TokensController
    Toolchest::Oauth::TokensController.prepend(ToolchestRefreshRotation::TokensController)
  end
end
