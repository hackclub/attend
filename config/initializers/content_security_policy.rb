# Be sure to restart your server when you modify this file.

# Define an application-wide content security policy.
# See the Securing Rails Applications Guide for more information:
# https://guides.rubyonrails.org/security.html#content-security-policy-header

require Rails.root.join("app/services/docuseal/host_config")

Rails.application.configure do
  docuseal_origins = Docuseal::HostConfig.all_hosts.map { |h| "https://#{h}" }

  # Usage analytics (lib/umami_analytics.rb): the tracker script, and where it sends.
  umami = UmamiAnalytics.enabled? ? [ UmamiAnalytics.origin ] : []

  # Mintlify's docs assistant widget (app/views/shared/_mintlify_assistant).
  # widget.mintlify.com serves the loader, runtime and its fonts; api. carries
  # config, messages and feedback; ph. is their analytics; hcaptcha is the bot
  # check in front of the assistant and renders in its own frame. Drop any of
  # these and the widget fails silently.
  mintlify_widget = "https://widget.mintlify.com"
  mintlify_api = %w[https://api.mintlify.com https://ph.mintlify.com]
  hcaptcha = %w[https://js.hcaptcha.com https://*.hcaptcha.com]
  # Video players a training lesson can use (TrainingLesson::VIDEO_LINKS):
  # their frames, plus the player APIs training_video_controller.js loads to
  # stop learners seeking ahead.
  training_video_players = %w[https://www.youtube-nocookie.com https://www.youtube.com https://player.vimeo.com]
  training_video_apis = %w[https://www.youtube.com https://player.vimeo.com]
  # Google Maps JS API with the Places library: the venue address field and
  # address_autocomplete_controller.js. The loader pulls its modules from
  # maps.googleapis.com and maps.gstatic.com, and fetches predictions from
  # maps.googleapis.com. Without these the script is blocked and the field
  # silently shows no suggestions.
  google_maps = %w[https://maps.googleapis.com https://maps.gstatic.com]
  # Direct uploads (helpers/direct_upload.js) PUT photos straight to the R2
  # bucket, addressed as <bucket>.<account>.r2.cloudflarestorage.com. Scoped
  # to our account so a script can't post data to anyone else's bucket. If
  # this is missing the upload fails and the form posts the file instead.
  r2_account_id = Rails.application.credentials.dig(:cloudflare_r2, :account_id)
  r2_buckets = r2_account_id.present? ? [ "https://*.#{r2_account_id}.r2.cloudflarestorage.com" ] : []

  config.content_security_policy do |policy|
    policy.default_src :self
    policy.font_src    :self, :data, "https://cdn.docuseal.com", *docuseal_origins, mintlify_widget
    policy.img_src     :self, :data, :https
    policy.object_src  :none
    # Uploaded lesson videos stream from the storage bucket.
    policy.media_src   :self, :https
    policy.script_src  :self, "https://cdn.docuseal.com", *docuseal_origins, "https://cdn.cloudflare.com", "https://unpkg.com", "https://cdn.jsdelivr.net", "https://challenges.cloudflare.com", "https://plausible.io", *umami, mintlify_widget, *hcaptcha, *training_video_apis, *google_maps
    policy.style_src   :self, :unsafe_inline, "https://cdn.docuseal.com", *docuseal_origins, "https://cdn.jsdelivr.net", mintlify_widget
    policy.connect_src :self, "https://api.docuseal.com", *docuseal_origins, "ws://localhost:9876", "ws://127.0.0.1:9876", "https://challenges.cloudflare.com", "https://plausible.io", *umami, mintlify_widget, *mintlify_api, *hcaptcha, *google_maps, *r2_buckets
    policy.frame_src   :self, *docuseal_origins, "https://challenges.cloudflare.com", *hcaptcha, *training_video_players
    policy.frame_ancestors :self
    policy.base_uri    :self
    # HCA sign-in: the button posts to /users/auth/hack_club (self), which then
    # 302s to auth.hackclub.com/oauth/authorize. Browsers enforce form-action
    # across the whole redirect chain, so the OAuth host has to be listed here
    # or the POST is blocked before it ever leaves the page. The same goes for
    # connecting GitHub and itch.io accounts (ConnectedAccountsController)
    # and an event's Airtable sync (Admin::AirtableConnectionsController),
    # and for "Add to LinkedIn" on a training badge, which posts to Attend and
    # is 302'd to LinkedIn's add-to-profile form (Training::AwardsController).
    policy.form_action :self, *docuseal_origins, "https://auth.hackclub.com", "https://github.com", "https://itch.io", "https://www.linkedin.com",
      "https://airtable.com"
  end

  # A fresh nonce per response for the importmap and our inline scripts. Not
  # the session id: that's stable for the life of the session, so it would be
  # reusable by an injected script and would sit in the page markup on every
  # render. Nothing here caches HTML, so per-response costs us nothing.
  config.content_security_policy_nonce_generator = ->(_request) { SecureRandom.base64(16) }
  config.content_security_policy_nonce_directives = %w[script-src]

  # The MCP OAuth consent screen needs form-action to also cover the client's
  # registered redirect_uri — same redirect-chain enforcement as the HCA note
  # above, but the hosts are per-client, so it's appended per request instead
  # of listed here. See ToolchestRedirectFormAction.
  config.to_prepare do
    unless Toolchest::Oauth::AuthorizationsController < ToolchestRedirectFormAction
      Toolchest::Oauth::AuthorizationsController.include(ToolchestRedirectFormAction)
    end
  end

  # Enforced, not report-only. script-src has no `unsafe-inline`, so injected
  # markup can't run: an <img onerror=...> smuggled into a participant's name
  # is inert even if some future template forgets to escape it. Keeping this
  # true means no inline <script> without a nonce and no inline event
  # handlers anywhere — spec/requests/content_security_policy_spec.rb checks
  # both on every render.
  config.content_security_policy_report_only = false
end
