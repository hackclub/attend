# Usage analytics on Hack Club's self-hosted Umami. The tracker goes in every
# layout's <head> (app/views/shared/_umami.html.erb), and
# app/javascript/utils/umami.js decides what it sends: pageviews, form
# submissions, clicks, downloads, outbound links, JavaScript errors and page
# speed, with credential paths and query values kept out.
#
# On in production only. Set UMAMI_WEBSITE_ID to send somewhere else (another
# environment's website in Umami), or to "" to turn it off; UMAMI_HOST points
# at another Umami.
module UmamiAnalytics
  DEFAULT_HOST = "https://umami.k.hackclub.dev".freeze
  # "Attend (Prod)" in Umami.
  PRODUCTION_WEBSITE_ID = "f68d6d1c-5a8c-49d6-bbfe-4c7c56952726".freeze

  def self.website_id
    ENV.fetch("UMAMI_WEBSITE_ID") { PRODUCTION_WEBSITE_ID if Rails.env.production? }.presence
  end

  def self.enabled?
    website_id.present?
  end

  def self.host
    ENV.fetch("UMAMI_HOST", DEFAULT_HOST).presence&.chomp("/") || DEFAULT_HOST
  end

  # For the content security policy: the script and its /api/send both live here.
  def self.origin
    URI(host).then { |uri| "#{uri.scheme}://#{uri.host}#{":#{uri.port}" unless uri.port == uri.default_port}" }
  end

  def self.script_url
    "#{host}/script.js"
  end

  # Tags JavaScript errors with the commit that was running (the REVISION file
  # the image is built with).
  def self.release
    return @release if defined?(@release)

    revision = Rails.root.join("REVISION")
    @release = (revision.read.strip[0, 7].presence if revision.exist?)
  end
end
