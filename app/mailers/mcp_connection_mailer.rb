class McpConnectionMailer < ApplicationMailer
  # Who an approval goes to, in words: the site's host, or the device itself
  # for apps that listen locally or have their own URL scheme.
  def self.return_address(redirect_uri)
    uri = URI.parse(redirect_uri.to_s)
    return "an unknown address" if uri.scheme.blank?
    return "this device (#{uri.scheme}:)" unless %w[http https].include?(uri.scheme)
    return "this device" if %w[localhost 127.0.0.1 [::1]].include?(uri.host)

    uri.host.presence || "an unknown address"
  rescue URI::InvalidURIError
    "an unknown address"
  end

  # Sent whenever someone approves an app on the MCP consent screen:
  #   McpConnectionMailer.with(user:, application:, redirect_uri:, scopes:).connected.deliver_later
  def connected
    @app_name = params[:application].name.squish
    @return_address = self.class.return_address(params[:redirect_uri])
    @scopes = params[:scopes].to_s.split.map { |scope| Toolchest.configuration.scopes[scope]&.sub(" (sensitive)", "") || scope }

    @emailable = params[:user]

    mail(
      to: @emailable.email,
      reply_to: "attend@hackclub.com",
      subject: "[Attend] An app was connected to your account"
    )
  end
end
