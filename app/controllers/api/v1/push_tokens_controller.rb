module Api
  module V1
    class PushTokensController < BaseController
      def create
        token = register(params[:token])

        if token.errors.none?
          render json: { success: true }
        else
          render json: { error: token.errors.full_messages.join(", ") }, status: :unprocessable_entity
        end
      end

      def destroy
        token = current_user.push_tokens.find_by(token: params[:token])

        if token&.destroy
          render json: { success: true }
        else
          render json: { error: "Token not found" }, status: :not_found
        end
      end

      private

      # A push token belongs to a phone, not a person. When someone new signs
      # in on it, their alerts replace the last person's.
      def register(value)
        token = PushToken.find_or_initialize_by(token: value)
        token.update(user: current_user, platform: detect_platform(value))
        token
      rescue ActiveRecord::RecordNotUnique
        # The same phone registered twice at once.
        retry
      end

      def detect_platform(token)
        return "expo" if token&.start_with?("ExponentPushToken")
        "unknown"
      end
    end
  end
end
