# frozen_string_literal: true

module TradersPost
  # Included in what holds a token or a secret. ActiveSupport serializes an object through `as_json`, and its own reads every member or
  # instance variable, so JSON of these is their `inspect` text, which leaves the secrets out. Not part of the public API.
  module RedactedJson
    def as_json(*)
      inspect
    end

    def to_json(*args)
      inspect.to_json(*args)
    end
  end

  # The checks of a `proxy:`. The client and the OAuth helpers give it to libcurl, which takes more kinds than the tunnel of a
  # stream does. No message repeats the address, which may hold a password. Not part of the public API.
  module ProxyAddress
    # What libcurl reads as a proxy: `[scheme://][user[:password]@]host[:port]`, an IPv6 host in brackets.
    FORM = %r{
      \A(?:(?:https?|socks4a?|socks5h?)://)?
      (?:[^/?#]*@)?
      (?:\[[0-9a-f:.]+(?:%[^\]\s/?#@]+)?\]|[^\[\]:@/?#\s]+)
      (?::(?<port>\d{1,5}))?
      (?:[/?#]\S*)?\z
    }ix.freeze
    private_constant :FORM

    # For REST calls.
    # @return [String, nil] the address; an empty one stays empty, which libcurl reads as "no proxy at all"
    # @raise [ConfigurationError] for what cannot be a proxy
    def self.check(proxy)
      return nil if proxy.nil?

      text = proxy.to_s
      return text if text.empty?

      form = !text.b.match?(/[\x00-\x1f\x7f]/n) && text.valid_encoding? && FORM.match(text)
      return text if form && (form[:port].nil? || form[:port].to_i.between?(1, 65_535))

      raise ConfigurationError, 'proxy is not an address libcurl can use: [scheme://][user:password@]host[:port], with the scheme ' \
                                'http, https, socks4, socks4a, socks5 or socks5h'
    end

    # For a stream, which writes CONNECT itself: an `http://` address only.
    # @return [URI::HTTP]
    # @raise [ConfigurationError]
    def self.tunnel(proxy)
      uri = URI(proxy)
      raise ArgumentError unless uri.scheme == 'http' && !uri.hostname.to_s.empty? && uri.port.to_i.between?(1, 65_535)

      [uri.user, uri.password].compact.each { |part| userinfo(part) }
      uri
    rescue URI::InvalidURIError, ArgumentError
      # the errors of Ruby's parsers repeat the address or the password, so none goes along
      raise ConfigurationError, 'a stream opens its tunnel through the proxy with CONNECT, so its proxy: must be an http://host:port ' \
                                'address, with the user and password percent-encoded (REST calls take other kinds)', cause: nil
    end

    # A user or a password of a proxy address, percent-decoded as RFC 3986 has it: a `+` is a plus, not a space as in a form.
    def self.userinfo(part)
      URI.decode_www_form_component(part.gsub('+', '%2B'))
    end
  end

  # What can go out in a request header: printable ASCII and tabs. libcurl fails a line break only after a call counts as sent, and sends
  # other bytes as they are. Not part of the public API.
  module HeaderValue
    def self.sendable?(value)
      value.to_s.b.match?(/\A[\t\x20-\x7e]*\z/n)
    end

    # The User-Agent of a client or the OAuth helpers: the gem's, then the app's `user_agent:`.
    # @raise [ConfigurationError]
    def self.user_agent(suffix)
      agent = "traderspost-ruby/#{VERSION}"
      return agent if suffix.nil? || suffix.to_s.empty?
      raise ConfigurationError, 'user_agent: has a line break, a control character or a character outside ASCII' unless sendable?(suffix)

      "#{agent} #{suffix}"
    end
  end

  # The `token_provider:` of a client: asked for the current access token before every request, never cached. Not part of the public API.
  class TokenSource
    include RedactedJson

    # Whether a token can be a header value: a token has no tab either.
    def self.sendable?(token)
      HeaderValue.sendable?(token) && !token.include?("\t")
    end

    def initialize(provider)
      @provider = provider
    end

    # @return [String]
    # @raise [TokenProviderError] when the provider raises or does not return a token: nothing was sent
    def token
      value = begin
        @provider.call
      rescue StandardError => e
        raise TokenProviderError, "The token provider failed (#{e.class.name || 'an error'}), so the call was not sent."
      end
      # bytes, so that a broken encoding is refused like any other and `strip` cannot raise on it
      text = value.to_s.b.strip
      return text.force_encoding(Encoding::UTF_8) if value.is_a?(String) && !text.empty? && self.class.sendable?(text)

      raise TokenProviderError, 'The token provider did not return a token that can be sent, so the call was not sent.'
    end

    def inspect
      "#<#{self.class.name}>"
    end
  end

  # The `ca_file:` of the client and the OAuth helpers. Not part of the public API.
  module CaFile
    # @return [String, nil] nil when it is left out or empty
    # @raise [ConfigurationError] when the file cannot be read
    def self.check(path)
      return nil if path.nil? || path.to_s.strip.empty?
      raise ConfigurationError, "ca_file is not a file that can be read: #{path}" unless File.file?(path) && File.readable?(path)

      path.to_s
    end
  end
end
