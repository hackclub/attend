module Api
  module V1
    module Onboarding
      # Answers a browser's CORS preflight for the Registration API.
      #
      # A preflight carries no token, so there's no telling which event it is
      # for. It says yes to any origin and gives nothing away by doing so: the
      # request that follows is only readable by the page that made it if the
      # event lists that origin (BaseController#allow_registration_site_origin),
      # and it still needs a token.
      class CorsController < ActionController::API
        def preflight
          origin = request.headers["Origin"]
          return head :no_content if origin.blank?

          response.set_header("Access-Control-Allow-Origin", origin)
          response.set_header("Access-Control-Allow-Methods", BaseController::ALLOWED_METHODS)
          response.set_header("Access-Control-Allow-Headers", BaseController::ALLOWED_HEADERS)
          response.set_header("Access-Control-Max-Age", "600")
          response.set_header("Vary", "Origin")
          head :no_content
        end
      end
    end
  end
end
