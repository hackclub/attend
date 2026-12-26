require_relative "boot"

require "rails"
# Pick the frameworks you want:
require "active_model/railtie"
require "active_job/railtie"
require "active_record/railtie"
require "active_storage/engine"
require "action_controller/railtie"
require "action_mailer/railtie"
# require "action_mailbox/engine"
# require "action_text/engine"
require "action_view/railtie"
require "action_cable/engine"
# require "rails/test_unit/railtie"

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

require_relative "../lib/middleware/malformed_request_guard"
require_relative "../lib/middleware/strip_client_forwarded_header"
require_relative "../lib/middleware/get_write_detector"
require_relative "../lib/credential_paths"
require_relative "../lib/umami_analytics"

module Attend
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 8.1

    # Please, add to the `ignore` list any other `lib` subdirectories that do
    # not contain `.rb` files, or that should not be reloaded or eager loaded.
    # Common ones are `templates`, `generators`, or `middleware`, for example.
    config.autoload_lib(ignore: %w[assets fonts tasks omniauth middleware credential_paths.rb umami_analytics.rb])

    # Configuration for the application, engines, and railties goes here.
    #
    # These settings can be overridden in specific environments using the files
    # in config/environments, which are processed later.
    #
    # config.time_zone = "Central Time (US & Canada)"
    # config.eager_load_paths << Rails.root.join("extras")

    # Don't generate system test files.
    config.generators.system_tests = nil

    # Discards sends to Postmark-suppressed addresses instead of erroring.
    config.action_mailer.delivery_job = "MailDeliveryJob"

    # Rack raises this for a malformed multipart body, but Rails doesn't map
    # it to a status, so a garbage upload was a 500 instead of a 400.
    config.action_dispatch.rescue_responses["Rack::Multipart::BoundaryTooLongError"] = :bad_request
    # ...and a POST raises it from Rack::MethodOverride, above ShowExceptions.
    config.middleware.insert_before Rack::MethodOverride, MalformedRequestGuard

    # Ahead of everything that reads the client's IP, host or scheme.
    config.middleware.insert_before 0, StripClientForwardedHeader

    # Records SQL writes made while serving a GET (test, or GET_WRITE_DETECTOR=1).
    GetWriteDetector.install!(self)
  end
end
