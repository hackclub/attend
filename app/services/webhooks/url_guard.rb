require "resolv"
require "ipaddr"

module Webhooks
  # Decides whether a webhook URL is somewhere Attend should POST to.
  #
  # Organisers type these in, and Attend's servers make the request, so a URL
  # pointing at an internal address would let someone reach services that are
  # only meant to be reachable from inside the network. A URL has to be https
  # and has to resolve only to public addresses. The check runs when the
  # endpoint is saved and again before every delivery (the delivery connects
  # to the address that was checked, so a DNS answer can't change in between).
  module UrlGuard
    BLOCKED_RANGES = %w[
      0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
      192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24
      203.0.113.0/24 224.0.0.0/4 240.0.0.0/4
      ::/128 ::1/128 64:ff9b::/96 fc00::/7 fe80::/10 ff00::/8 2001:db8::/32
    ].map { |range| IPAddr.new(range) }.freeze

    module_function

    # nil when the URL is fine, otherwise what is wrong with it.
    def problem_with(url)
      uri = parse(url)
      return "must be a full https:// URL" unless uri
      return "must not include a username or password" if uri.userinfo.present?
      return nil if local_development?(uri)
      return "must use https" unless uri.scheme == "https"

      addresses = resolve(uri.host)
      return "couldn't be resolved" if addresses.empty?
      return "must be a public address" unless addresses.all? { |address| public_address?(address) }

      nil
    end

    # The address to connect to for this URL, or nil if it isn't allowed.
    def safe_address_for(url)
      uri = parse(url)
      return nil if uri.nil? || problem_with(url)
      return resolve(uri.host).first if local_development?(uri)

      resolve(uri.host).find { |address| public_address?(address) }
    end

    def parse(url)
      uri = URI.parse(url.to_s.strip)
      uri if uri.is_a?(URI::HTTP) && uri.host.present?
    rescue URI::InvalidURIError
      nil
    end

    def resolve(host)
      bare = host.to_s.delete_prefix("[").delete_suffix("]")
      return [ bare ] if ip?(bare)

      Resolv.getaddresses(bare)
    rescue Resolv::ResolvError, SocketError
      []
    end

    def public_address?(address)
      ip = IPAddr.new(address)
      ip = ip.native if ip.ipv4_mapped?
      BLOCKED_RANGES.none? { |range| range.include?(ip) }
    rescue IPAddr::InvalidAddressError
      false
    end

    def ip?(value)
      IPAddr.new(value)
      true
    rescue IPAddr::InvalidAddressError
      false
    end

    # Someone building a site on their own machine points the webhook at
    # localhost. Only ever in development.
    def local_development?(uri)
      Rails.env.development? && %w[localhost 127.0.0.1].include?(uri.host)
    end
  end
end
