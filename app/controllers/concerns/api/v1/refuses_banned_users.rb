module Api
  module V1
    # RestrictsBannedUsers for the mobile app: anyone on an active ban is
    # refused with a 403 instead of the participant-facing screens. Staff are
    # exempt for the same reason. Include it after whatever authenticates.
    module RefusesBannedUsers
      extend ActiveSupport::Concern

      BANNED_MESSAGE = "This account is restricted from attending Hack Club events. " \
        "Email attend@hackclub.com if you think this is a mistake.".freeze

      private

      def refuse_banned_user
        render_banned if banned_from_app?(current_user)
      end

      def banned_from_app?(user)
        user.present? && !user.admin? && Ban.user_banned?(user)
      end

      def render_banned
        render json: { error: BANNED_MESSAGE }, status: :forbidden
      end
    end
  end
end
