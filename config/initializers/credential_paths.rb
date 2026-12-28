# See lib/credential_paths.rb. Sentry, traces, AppSignal and Rack::Attack are
# covered in their own initializers.
ActiveSupport.on_load(:action_dispatch_request) { prepend CredentialPaths::FilteredPath }

# "Redirected to ..." lines.
Rails.application.config.filter_redirect << CredentialPaths::PATTERN
