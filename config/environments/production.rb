require "active_support/core_ext/integer/time"

Rails.application.configure do
  # Settings specified here will take precedence over those in config/application.rb.

  # Code is not reloaded between requests.
  config.enable_reloading = false

  # Eager load code on boot for better performance and memory savings (ignored by Rake tasks).
  config.eager_load = true

  # Full error reports are disabled.
  config.consider_all_requests_local = false

  # Turn on fragment caching in view templates.
  config.action_controller.perform_caching = true

  # Cache assets for far-future expiry since they are all digest stamped.
  config.public_file_server.headers = { "cache-control" => "public, max-age=#{1.year.to_i}" }

  # Enable serving of images, stylesheets, and JavaScripts from an asset server.
  # config.asset_host = "http://assets.example.com"

  # Store uploaded files on Cloudflare R2 (see config/storage.yml for options).
  config.active_storage.service = :cloudflare_r2
  # Serve attachments through Rails proxy routes so <img src> URLs are stable
  # and don't expire (presigned R2 URLs caused intermittent broken images).
  config.active_storage.resolve_model_to_route = :rails_storage_proxy

  # TLS ends at the ingress, so treat every request that reaches the app as
  # HTTPS. This also keeps the app from redirecting health probes and
  # in-cluster calls, which arrive over plain HTTP; sending browsers from
  # http:// to https:// is the ingress's job.
  config.assume_ssl = true

  # Mark cookies Secure and send Strict-Transport-Security. Only for the host
  # itself: other names under it aren't this app's to speak for.
  config.force_ssl = true
  config.ssl_options = { hsts: { subdomains: false } }

  # Log to STDOUT with the current request id as a default log tag.
  config.log_tags = [ :request_id ]
  config.logger   = ActiveSupport::TaggedLogging.logger(STDOUT)

  # Change to "debug" to log everything (including potentially personally-identifiable information!).
  config.log_level = ENV.fetch("RAILS_LOG_LEVEL", "info")

  # Prevent health checks and Slack webhooks from clogging up the logs.
  config.silence_healthcheck_path = "/up"

  Rails.application.config.after_initialize do
    Rails::Rack::Logger.class_eval do
      alias_method :original_call, :call

      def call(env)
        if env["PATH_INFO"] == "/api/v1/slack/events"
          Rails.logger.silence { original_call(env) }
        else
          original_call(env)
        end
      end
    end
  end

  # Don't log any deprecations.
  config.active_support.report_deprecations = false

  # Replace the default in-process memory cache store with a durable alternative.
  config.cache_store = :solid_cache_store

  # Replace the default in-process and non-durable queuing backend for Active Job.
  config.active_job.queue_adapter = :solid_queue
  config.solid_queue.connects_to = { database: { writing: :queue } }

  # Raise delivery errors in production
  config.action_mailer.raise_delivery_errors = true

  # Set host to be used by links generated in mailer templates.
  config.action_mailer.default_url_options = { host: ENV.fetch("APP_HOST", "attend.hackclub.com"), protocol: "https" }

  # Use Postmark for transactional email delivery
  config.action_mailer.delivery_method = :postmark
  config.action_mailer.postmark_settings = {
    api_token: ENV["POSTMARK_API_TOKEN"] || Rails.application.credentials.dig(:postmark, :api_token)
  }

  # Enable locale fallbacks for I18n (makes lookups for any locale fall back to
  # the I18n.default_locale when a translation cannot be found).
  config.i18n.fallbacks = true

  # Do not dump schema after migrations.
  config.active_record.dump_schema_after_migration = false

  # Only use :id for inspections in production.
  config.active_record.attributes_for_inspect = [ :id ]

  # Enable DNS rebinding protection and other `Host` header attacks.
  config.hosts = [
    Rails.application.credentials.dig(:app_host),
    /.*\.hackclub\.com/
  ].compact

  # Skip DNS rebinding protection for the default health check endpoint.
  config.host_authorization = { exclude: ->(request) { request.path == "/up" } }
end
