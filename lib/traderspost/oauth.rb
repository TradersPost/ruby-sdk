# frozen_string_literal: true

require 'json'
require 'openssl'
require 'securerandom'
require 'time'
require 'uri'

module TradersPost
  # A permission an OAuth app asks for and a token carries. A token acts for one account and only within its scopes.
  module Scope
    READ_ACCOUNT = 'read:account'
    READ_TRADING = 'read:trading'
    WRITE_CONFIG = 'write:config'
    WRITE_TRADING_PAPER = 'write:trading:paper'
    WRITE_TRADING_LIVE = 'write:trading:live'
    STREAM_MARKET = 'stream:market'
    STREAM_TRADING = 'stream:trading'

    # Every scope of the API.
    ALL = [READ_ACCOUNT, READ_TRADING, WRITE_CONFIG, WRITE_TRADING_PAPER, WRITE_TRADING_LIVE, STREAM_MARKET, STREAM_TRADING].freeze

    # The scopes to ask for when the app has no reason to ask for more: everything except trading with real money, which an app asks for on
    # purpose with {WRITE_TRADING_LIVE}.
    # @return [Array<String>]
    def self.defaults
      [READ_ACCOUNT, READ_TRADING, WRITE_CONFIG, WRITE_TRADING_PAPER, STREAM_MARKET, STREAM_TRADING]
    end
  end

  # What the OAuth helpers raise when an endpoint refuses the request (RFC 6749 section 5.2: `code` is `invalid_grant`, `invalid_client`,
  # `invalid_scope`, `invalid_target`, `temporarily_unavailable`, ...), when the person refused the approval (`access_denied` on the redirect),
  # or when the redirect is not the answer to this request ({STATE_MISMATCH}, {ISSUER_MISMATCH}). It is not an {ApiError}: the API's own
  # answers are. A failure to reach the server is not one either: it is a {ConnectionError} or a {TimeoutError}.
  #
  # The message carries the code, the description and the status, never a token or a secret.
  class OAuthError < Error
    # A redirect whose state is not the one of the authorization request: it belongs to another sign-in, so its code is not used.
    STATE_MISMATCH = 'state_mismatch'
    # A redirect from another authorization server than the one asked (RFC 9207), or with no issuer.
    ISSUER_MISMATCH = 'issuer_mismatch'
    # A redirect that carries neither a code nor an error.
    MISSING_CODE = 'missing_code'
    # An answer of an OAuth endpoint that is not the JSON the standard describes.
    BAD_RESPONSE = 'bad_response'

    # @return [String, nil] the `error_description`, for a person to read
    attr_reader :description
    # @return [String, nil] the WWW-Authenticate header of the answer, which names the scheme a client must authenticate with
    attr_reader :challenge

    # @param code [String] the `error` of the answer
    # @param status [Integer] the HTTP status of the answer, 0 for an error found on a redirect
    # @param retry_after [Float, nil] seconds the server asked to wait (the 429 of the token endpoint)
    def initialize(code:, description: nil, status: 0, retry_after: nil, challenge: nil)
      message = "oauth #{code}"
      message += ": #{description}" unless description.nil? || description.to_s.empty?
      message += " (HTTP #{status})" if status.to_i.positive?
      super(message, status: status, code: code, retry_after: retry_after)
      @description = description
      @challenge = challenge
      # The code of a refused request is not spent by a 429, so only that answer is worth repeating (the standard errors say nothing else).
      self.retryable = status.to_i == 429
    end

    # Ruby's own format: an OAuth error has no request id or problem to add.
    def detailed_message(highlight: false, **)
      return message unless Exception.method_defined?(:detailed_message)

      Exception.instance_method(:detailed_message).bind_call(self, highlight: highlight)
    end
  end

  # The sign-in of an app that acts for other people: it builds the authorization request, reads the redirect, trades the code for tokens and
  # renews them (OAuth 2.1 authorization code with PKCE). It needs no token and no {Client}: give the access token it returns to
  # `TradersPost::Client.new`. It holds no state a call changes, so one instance is shared by every thread.
  #
  #   oauth = TradersPost::OAuth.new(client_id: 'my-app')
  #   request = oauth.new_authorization_request(redirect_uri: 'https://app.example/cb', scopes: TradersPost::Scope.defaults)
  #   # keep request.state and request.code_verifier in the session, send the person to request.url, then on the redirect:
  #   code = TradersPost::OAuth.parse_callback(callback_url, state: request.state, issuer: oauth.discover.issuer)
  #   tokens = oauth.exchange(code: code, redirect_uri: 'https://app.example/cb', code_verifier: request.code_verifier)
  #   client = TradersPost::Client.new(tokens.access_token)
  class OAuth
    include RedactedJson

    # The sign-in page of the production API.
    DEFAULT_AUTHORIZATION_URL = 'https://app.traderspost.io/oauth/authorize'
    # The most an OAuth endpoint's answer is read to: they are small, and a larger one is not one of theirs.
    BODY_LIMIT = 1 << 20
    # The longest wait or lifetime taken from an answer, in seconds (ten years): a larger number is a mistake or an attack, not a time.
    MAX_SECONDS = 315_360_000
    # The longest timeout taken, in seconds (an hour): a call that waits longer is a hung worker, not a slow server.
    MAX_TIMEOUT = 3600
    # What no address of the helpers may hold: whitespace, control characters (`\x00-\x20`, `\x7f`) and the backslash, which a parser may read as a slash.
    UNSAFE_ADDRESS = /[\\\x00-\x20\x7f]/
    # Schemes a browser runs or loads itself, so they never reach an app (as the server's `RedirectUriPolicy`).
    BROWSER_SCHEMES = %w[javascript vbscript data blob file filesystem about ftp ws wss].freeze
    CLIENT_AUTH_METHODS = %i[none client_secret_post client_secret_basic].freeze
    VERIFIER_PATTERN = /\A[A-Za-z0-9\-._~]{43,128}\z/
    private_constant :BODY_LIMIT, :MAX_SECONDS, :MAX_TIMEOUT, :UNSAFE_ADDRESS, :BROWSER_SCHEMES, :VERIFIER_PATTERN

    # What the authorization server says about itself (RFC 8414).
    OAuthMetadata = Struct.new(:issuer, :authorization_endpoint, :token_endpoint, :registration_endpoint, :scopes_supported, :response_types_supported,
                          :grant_types_supported, :code_challenge_methods_supported, :token_endpoint_auth_methods_supported,
                          :authorization_response_iss_parameter_supported, :client_id_metadata_document_supported, keyword_init: true)

    # What the API says about itself as a resource (RFC 9728): which authorization servers issue its tokens.
    ProtectedResourceMetadata = Struct.new(:resource, :authorization_servers, :scopes_supported, :bearer_methods_supported, keyword_init: true)

    # The sign-in page to send the person to, and what to keep until they come back. Keep `code_verifier` and `state` where the redirect can
    # find them (a session on the server, never the browser's address).
    #
    # - `url`: the page to send the person to;
    # - `state`: compared with the `state` of the redirect ({OAuth.parse_callback} does);
    # - `code_verifier`: the secret half of the PKCE pair, which {OAuth#exchange} sends.
    AuthorizationRequest = Struct.new(:url, :state, :code_verifier, keyword_init: true) do
      include RedactedJson

      def inspect
        "#<#{self.class.name} url=#{url.inspect} state=#{state.inspect}>"
      end
      alias_method :to_s, :inspect

      # `pp` (IRB, Rails consoles, test diffs) prints the members unless told otherwise.
      def pretty_print(printer)
        printer.text(inspect)
      end
    end

    # The app the server made. `client_secret` is in the answer once. Its text never shows the secret.
    RegisteredClient = Struct.new(:client_id, :client_secret, :client_id_issued_at, :client_secret_expires_at, :client_name, :redirect_uris,
                                  :grant_types, :response_types, :token_endpoint_auth_method, keyword_init: true) do
      include RedactedJson

      def inspect
        "#<#{self.class.name} client_id=#{client_id.inspect} client_name=#{client_name.inspect}>"
      end
      alias_method :to_s, :inspect

      # `pp` (IRB, Rails consoles, test diffs) prints the members unless told otherwise.
      def pretty_print(printer)
        printer.text(inspect)
      end
    end

    # What the token endpoint gives: store it, and give `access_token` to {Client}.
    #
    # - `token_type`: `Bearer`;
    # - `refresh_token`: renews the access token; it is replaced at each renewal, so store the new one (nil when the grant has none);
    # - `scopes`: what the token may do, which can be less than was asked;
    # - `expires_at`: a Time, when the access token stops working (nil when the server did not say).
    #
    # Its text never shows the tokens.
    TokenSet = Struct.new(:access_token, :token_type, :refresh_token, :scopes, :expires_at, keyword_init: true) do
      include RedactedJson

      # Whether the access token is past `expires_at`, or will be within `margin` seconds: renew before a call, not after the 401. Any margin
      # is safe, an infinite one included (the time left is compared with it, nothing is added to a Time).
      def expired?(margin = 0)
        !expires_at.nil? && margin > expires_at - Time.now
      end

      def inspect
        "#<#{self.class.name} scopes=#{scopes.inspect} expires_at=#{expires_at&.getutc&.iso8601.inspect}>"
      end
      alias_method :to_s, :inspect

      # `pp` (IRB, Rails consoles, test diffs) prints the members unless told otherwise.
      def pretty_print(printer)
        printer.text(inspect)
      end
    end

    # The JSON an app hosts at its own https address to use that address as its client id, with no registration
    # (`client_id_metadata_document_supported`). The server fetches it when someone first approves the app. It is always a public app.
    #
    # `client_id` is the address the document is served from: https, with a path and no fragment. `client_uri` and `logo_uri` are optional and
    # left out of the document when empty.
    ClientMetadataDocument = Struct.new(:client_id, :client_name, :redirect_uris, :client_uri, :logo_uri, keyword_init: true) do
      # The same document for what serializes through `as_json` (ActiveSupport would list the members without the fixed fields).
      def as_json(*)
        to_document.transform_keys(&:to_s)
      end

      # The limits of the server (`App\OAuth\ClientMetadata`): a client id and a name of 100 characters, 1 to 20 redirect URIs.
      # @raise [InvalidArgumentError]
      # @return [self]
      def validate!
        invalid = 'the client id of a client metadata document is the https address it is served from: a host and a path, no query, user ' \
                  'information, fragment or dot segment, and at most 100 characters'
        raise InvalidArgumentError, invalid unless OAuth.document_address?(client_id)
        unless client_name.is_a?(String) && !client_name.strip.empty? && client_name.bytesize <= 100
          raise InvalidArgumentError, 'a client metadata document needs a client_name of at most 100 characters'
        end

        uris = redirect_uris
        raise InvalidArgumentError, 'a client metadata document needs 1 to 20 redirect_uris' unless uris.is_a?(Array) && uris.length.between?(1, 20)
        unless uris.all? { |uri| OAuth.redirect_uri?(uri) }
          raise InvalidArgumentError, 'a redirect URI is https, http on a loopback host, or a private-use scheme such as com.example.app:/oauth2redirect'
        end

        self
      end

      # The document as a Hash, with the fixed fields a public app has.
      # @raise [InvalidArgumentError]
      def to_document
        validate!
        document = { client_id: client_id, client_name: client_name, redirect_uris: redirect_uris }
        document[:client_uri] = client_uri unless client_uri.to_s.empty?
        document[:logo_uri] = logo_uri unless logo_uri.to_s.empty?
        document.merge(grant_types: %w[authorization_code refresh_token], response_types: %w[code], token_endpoint_auth_method: 'none')
      end

      # The document as JSON text, to serve at `client_id`.
      # @raise [InvalidArgumentError]
      def to_json(*args)
        JSON.generate(to_document, *args)
      end
    end

    # A PKCE code verifier (RFC 7636): 43 characters of the unreserved set, from 32 random bytes.
    # @return [String]
    def self.new_code_verifier
      SecureRandom.urlsafe_base64(32, false)
    end

    # The S256 challenge of a verifier: the Base64 URL encoding, without padding, of its SHA-256.
    # @return [String]
    def self.code_challenge(verifier)
      [OpenSSL::Digest::SHA256.digest(verifier.to_s)].pack('m0').tr('+/', '-_').delete('=')
    end

    # The `resource_metadata` of the WWW-Authenticate header of a 401 or 403 (RFC 9728), where a client that knows only the API finds its
    # authorization server; nil when the header does not carry one. {OAuthError#challenge} keeps the header of a refused OAuth call.
    # @return [String, nil]
    def self.resource_metadata_url(www_authenticate)
      www_authenticate.to_s.scrub[/resource_metadata="([^"]+)"/i, 1]
    end

    # Reads the address the person came back to and returns the authorization code. It refuses, with an {OAuthError} and before anything
    # else, a redirect whose state is not the one of the request ({OAuthError::STATE_MISMATCH}) or whose `iss` is not the issuer of the
    # authorization server ({OAuthError::ISSUER_MISMATCH}, RFC 9207); then it raises the server's own refusal (`access_denied` when the
    # person said no) or, when there is none, returns the code. The code works once. A `state`, `iss` or `code` that is given twice is
    # refused as that error is (the first `error` is the one read).
    #
    # An address with a custom scheme (`com.example.app:/oauth2redirect?...` or `com.example.app:oauth2redirect?...`) is read the same way. The
    # query is read from the text as it is, leniently: a bad `%` escape or a character outside ASCII never turns the person's refusal into an
    # {InvalidArgumentError}.
    #
    # @param callback_url [String] the address the person came back to
    # @param state [String] the `state` of the {AuthorizationRequest}
    # @param issuer [String] the `issuer` of {#discover}
    # @return [String] the code
    # @raise [InvalidArgumentError] without a state or an issuer to compare with, or for text that is not an absolute address
    # @raise [OAuthError]
    def self.parse_callback(callback_url, state:, issuer:)
      raise InvalidArgumentError, 'parse_callback needs the state of the request and the issuer of the server' if state.to_s.empty? || issuer.to_s.empty?

      query = callback_query(callback_url)
      raise OAuthError.new(code: OAuthError::STATE_MISMATCH, description: 'the redirect does not belong to the sign-in that was started, so it was ignored') unless once_equal?(query['state'], state)
      raise OAuthError.new(code: OAuthError::ISSUER_MISMATCH, description: "the redirect came from another authorization server than #{issuer}") unless once_equal?(query['iss'], issuer)

      error = query['error']&.first.to_s
      raise OAuthError.new(code: error, description: query['error_description']&.first) unless error.empty?

      code = query['code']
      raise OAuthError.new(code: OAuthError::MISSING_CODE, description: 'the redirect carries no code') if code.nil? || code.length != 1 || code.first.empty?

      code.first
    end

    # Whether `uri` is the address of a client metadata document (the rules of the server's `assertDocumentUri`): https, a host, a path,
    # no query, user information or fragment, no dot segment, and at most 100 characters.
    def self.document_address?(uri)
      return false unless uri.is_a?(String) && !uri.empty? && uri.length <= 100 && !UNSAFE_ADDRESS.match?(uri) && !uri.include?('#') && !uri.include?('?')

      parsed = begin
        URI.parse(uri)
      rescue URI::InvalidURIError
        nil
      end
      return false unless parsed.is_a?(URI::HTTPS) && !parsed.host.to_s.empty? && parsed.userinfo.nil?

      path = parsed.path.to_s
      !path.empty? && path.split('/', -1).none? { |segment| ['.', '..'].include?(percent_decode(segment)) }
    end

    # Whether a redirect URI may be registered (the rules of the server's `RedirectUriPolicy`): https, http on a loopback host, or a private-use
    # scheme with a dot in it (RFC 8252), never a scheme the browser handles itself; no user information or fragment.
    def self.redirect_uri?(uri)
      return false unless uri.is_a?(String) && !uri.empty? && uri.length <= 2048 && !UNSAFE_ADDRESS.match?(uri) && !uri.include?('#')

      parsed = begin
        URI.parse(uri)
      rescue URI::InvalidURIError
        nil
      end
      return false if parsed.nil? || parsed.scheme.nil? || !parsed.userinfo.nil?

      scheme = parsed.scheme.downcase
      host = parsed.host.to_s
      if host.empty?
        return false if %w[http https].include?(scheme) || BROWSER_SCHEMES.include?(scheme) || !scheme.include?('.')

        return !(parsed.path.to_s.empty? && parsed.opaque.to_s.empty?)
      end
      return false if BROWSER_SCHEMES.include?(scheme)

      scheme != 'http' || loopback_host?(host)
    end

    # `localhost`, `127.0.0.1` and `[::1]`: the machine you are on, the only place plain http is allowed.
    def self.loopback_host?(host)
      %w[localhost 127.0.0.1 [::1]].include?(host.to_s.downcase)
    end

    # The values of each parameter of the query, in order (`+` is a space). Read from the text, not through a URI parser, so that nothing in
    # the query can fail the whole address.
    def self.callback_query(callback_url)
      text = callback_url.to_s
      scheme = text[/\A[A-Za-z][A-Za-z0-9+.\-]*:/]
      raise InvalidArgumentError, 'the redirect is not an absolute address' if scheme.nil?

      authority = text[scheme.length..][%r{\A//([^/?#]*)}, 1]
      begin
        URI.parse("#{scheme}//#{authority}") unless authority.nil?
      rescue URI::InvalidURIError => e
        raise InvalidArgumentError, "the redirect is not an address: #{e.message}"
      end
      raw = text.split('#', 2).first.split('?', 2)[1].to_s
      raw.split('&').each_with_object({}) do |pair, found|
        name, value = pair.split('=', 2)
        (found[percent_decode(name.to_s.tr('+', ' '))] ||= []) << percent_decode(value.to_s.tr('+', ' '))
      end
    end
    private_class_method :callback_query

    # Percent-decodes as far as it can: a `%` that is not followed by two hex digits stays as it is, and bytes that are not UTF-8 are replaced.
    def self.percent_decode(text)
      text.b.gsub(/%(\h\h)/n) { [Regexp.last_match(1)].pack('H2') }.force_encoding(Encoding::UTF_8).scrub
    end
    private_class_method :percent_decode

    # Whether a parameter that was given once equals the expected value, compared in constant time; a missing or repeated one never does.
    def self.once_equal?(values, expected)
      !values.nil? && values.length == 1 && secure_equal?(values.first, expected)
    end
    private_class_method :once_equal?

    # Compares in constant time, whatever the lengths (both sides are hashed first).
    def self.secure_equal?(given, expected)
      OpenSSL.fixed_length_secure_compare(OpenSSL::Digest::SHA256.digest(given.to_s), OpenSSL::Digest::SHA256.digest(expected.to_s))
    end
    private_class_method :secure_equal?

    # Seconds (a Float), from delta-seconds or an HTTP date; nil when it is missing or cannot be read (as for {Error#retry_after}).
    def self.parse_retry_after(value)
      return nil if value.nil?

      seconds = Float(value, exception: false)
      seconds ||= begin
        Time.httpdate(value.to_s) - Time.now
      rescue ArgumentError
        nil
      end
      return nil if seconds.nil? || seconds.to_f.nan? || seconds.negative?

      [seconds.to_f, MAX_SECONDS].min
    end
    private_class_method :parse_retry_after

    # @param base_url [String, nil] the API's address; the production API when omitted. The token and registration endpoints are found under it
    #   unless named below
    # @param client_id [String, nil] the app: a registered id, or the https address of its client metadata document
    # @param client_secret [String, nil] the secret of a confidential app, nil for a public one. Keep it out of source control
    # @param client_auth [Symbol, String, nil] how the secret is sent: `:none`, `:client_secret_post` or `:client_secret_basic`. `:client_secret_post`
    #   when there is a secret, else `:none`
    # @param http_client [#call, nil] sends a prepared `Typhoeus::Request` and answers a `Typhoeus::Response`, as for {Client#initialize}. It follows
    #   no redirect: a token request is never repeated at another address, since it carries a secret
    # @param timeout [Numeric] seconds a call may take, in total: finite and positive, and taken as 3600 at most
    # @param user_agent [String, nil] appended to the User-Agent of every request
    # @param ca_file [String, nil] a PEM bundle of certificate authorities to trust, for a private CA
    # @param proxy [String, nil] a proxy as libcurl reads one, `[scheme://][user:password@]host[:port]` (http, https, socks4, socks5...);
    #   `''` uses none at all, not even one of the environment
    # @param authorization_endpoint [String, nil] instead of the production sign-in page; {#with_metadata} sets the three endpoints from what the
    #   server said about itself
    # @param token_endpoint [String, nil] instead of `<base_url>/oauth/token`
    # @param registration_endpoint [String, nil] instead of `<base_url>/oauth/register`
    # @raise [ConfigurationError] for a base URL or an endpoint that is not an https address (http is for `localhost`, `127.0.0.1` and `[::1]`
    #   only), that holds user information (`user:password@`), whitespace, a control character or a backslash, for a timeout that is not finite
    #   and positive, a secret method without a secret, or an unknown method
    def initialize(client_id: nil, base_url: nil, client_secret: nil, client_auth: nil, http_client: nil, timeout: Client::DEFAULT_TIMEOUT,
                   user_agent: nil, ca_file: nil, proxy: nil, authorization_endpoint: nil, token_endpoint: nil, registration_endpoint: nil)
      @options = { client_id: client_id, base_url: base_url, client_secret: client_secret, client_auth: client_auth, http_client: http_client,
                   timeout: timeout, user_agent: user_agent, ca_file: ca_file, proxy: proxy, authorization_endpoint: authorization_endpoint,
                   token_endpoint: token_endpoint, registration_endpoint: registration_endpoint }.freeze
      @base_url = checked_base_url(base_url)
      @client_id = client_id
      @client_secret = client_secret.nil? || client_secret.to_s.empty? ? nil : client_secret.to_s
      @client_auth = checked_client_auth(client_auth)
      unless timeout.is_a?(Numeric) && timeout.real? && timeout.to_f.finite? && timeout.positive?
        raise ConfigurationError, 'timeout must be a finite, positive number of seconds'
      end
      raise ConfigurationError, 'http_client must respond to #call' unless http_client.nil? || http_client.respond_to?(:call)

      @http_client = http_client
      @timeout = [timeout, MAX_TIMEOUT].min
      @ca_file = CaFile.check(ca_file)
      @proxy = ProxyAddress.check(proxy)
      # A missing endpoint means the default ({#with_metadata} leaves out the ones a server did not announce).
      @authorization_endpoint = checked_endpoint(authorization_endpoint, 'authorization_endpoint')
      @token_endpoint = checked_endpoint(token_endpoint, 'token_endpoint')
      @registration_endpoint = checked_endpoint(registration_endpoint, 'registration_endpoint')
      @user_agent = HeaderValue.user_agent(user_agent)
    end

    # The same helpers with the endpoints the server announced (see {#discover}). An endpoint the server left blank keeps the value it has here.
    # @param metadata [OAuthMetadata]
    # @return [OAuth]
    def with_metadata(metadata)
      announced = lambda do |name|
        value = metadata.public_send(name)
        value.to_s.strip.empty? ? @options[name] : value
      end
      self.class.new(**@options, authorization_endpoint: announced.call(:authorization_endpoint), token_endpoint: announced.call(:token_endpoint),
                                 registration_endpoint: announced.call(:registration_endpoint))
    end

    # Reads the authorization server's description from the API host (`/.well-known/oauth-authorization-server`). The document must name the
    # address it was read from as its `issuer`, exactly (RFC 8414 section 3.3): the base URL without its trailing `/`, which is the address the
    # SDK reads from. Another text, a trailing `/` included, is refused: else a server could pass for another.
    # @return [OAuthMetadata]
    # @raise [OAuthError] `bad_response` when the issuer is missing or is another address
    def discover
      data = get_json("#{@base_url}/.well-known/oauth-authorization-server")
      issuer = data['issuer']
      unless issuer.is_a?(String) && issuer == @base_url
        raise OAuthError.new(code: OAuthError::BAD_RESPONSE, status: 200,
                             description: "the metadata document does not name #{@base_url} as its issuer, exactly (a trailing / is not part of it)")
      end

      OAuthMetadata.new(
        issuer: issuer, authorization_endpoint: string(data['authorization_endpoint']), token_endpoint: string(data['token_endpoint']),
        registration_endpoint: string(data['registration_endpoint']), scopes_supported: strings(data['scopes_supported']),
        response_types_supported: strings(data['response_types_supported']), grant_types_supported: strings(data['grant_types_supported']),
        code_challenge_methods_supported: strings(data['code_challenge_methods_supported']),
        token_endpoint_auth_methods_supported: strings(data['token_endpoint_auth_methods_supported']),
        authorization_response_iss_parameter_supported: data['authorization_response_iss_parameter_supported'] == true,
        client_id_metadata_document_supported: data['client_id_metadata_document_supported'] == true
      )
    end

    # Reads the API's description as a resource (`/.well-known/oauth-protected-resource`).
    # @return [ProtectedResourceMetadata]
    def protected_resource
      protected_resource_at("#{@base_url}/.well-known/oauth-protected-resource")
    end

    # Reads it from the address a 401 named (see {OAuth.resource_metadata_url}).
    # @return [ProtectedResourceMetadata]
    def protected_resource_at(metadata_url)
      raise InvalidArgumentError, 'the protected resource metadata address must be https (http only for the machine you are on)' unless secure_address?(metadata_url)

      data = get_json(metadata_url.to_s)
      ProtectedResourceMetadata.new(resource: string(data['resource']), authorization_servers: strings(data['authorization_servers']),
                                    scopes_supported: strings(data['scopes_supported']), bearer_methods_supported: strings(data['bearer_methods_supported']))
    end

    # Makes an app (`POST /oauth/register`), with no login and no review (RFC 7591).
    #
    # @param name [String, nil] shown on the approval screen, up to 100 characters
    # @param redirect_uris [Array<String>] 1 to 20 addresses: https, http on a loopback host, or a private-use scheme such as
    #   `com.example.app:/oauth2redirect`
    # @param client_auth [Symbol, String] `:none` (a public app that uses PKCE) or `:client_secret_post` (a confidential app that gets a secret)
    # @return [RegisteredClient]
    # @raise [InvalidArgumentError]
    def register(redirect_uris:, name: nil, client_auth: :none)
      raise InvalidArgumentError, 'an app needs at least one redirect URI' unless redirect_uris.is_a?(Array) && !redirect_uris.empty?

      method = client_auth.nil? || client_auth.to_s.empty? ? :none : client_auth.to_sym
      raise InvalidArgumentError, 'an app registers with the client authentication method none or client_secret_post' unless %i[none client_secret_post].include?(method)

      payload = { redirect_uris: redirect_uris, token_endpoint_auth_method: method.to_s }
      payload[:client_name] = name unless name.nil? || name.to_s.empty?
      data = send_request(:post, @registration_endpoint || "#{@base_url}/oauth/register", body: JSON.generate(payload), content_type: 'application/json', secret: true)
      raise bad_answer('the registration answer has no client_id', 0, secret: true) unless data['client_id'].is_a?(String) && !data['client_id'].empty?

      # Only the client_id is required: the secret is shown once, so a field of the wrong type is as good as missing, never a failed answer.
      RegisteredClient.new(
        client_id: data['client_id'], client_secret: optional_string(data['client_secret']), client_id_issued_at: optional_integer(data['client_id_issued_at']),
        client_secret_expires_at: optional_integer(data['client_secret_expires_at']), client_name: optional_string(data['client_name']),
        redirect_uris: strings(data['redirect_uris']), grant_types: strings(data['grant_types']), response_types: strings(data['response_types']),
        token_endpoint_auth_method: optional_string(data['token_endpoint_auth_method'])
      )
    end

    # Builds the authorization request with S256 PKCE and a state. It sends nothing. The authorization endpoint is the production page unless
    # another is set ({#with_metadata}).
    #
    # @param redirect_uri [String] where the person comes back to: one the app registered, exactly
    # @param scopes [Array<String>, nil] the permissions to ask for (see {Scope}). Without any, the server asks for the read scopes only
    # @param state [String, nil] ties the answer to this request; a random one when omitted (the better choice)
    # @param resource [String, nil] RFC 8707: the API address; the server accepts only `https://api.traderspost.io/`, so leave it out unless a
    #   server asks
    # @return [AuthorizationRequest]
    # @raise [InvalidArgumentError]
    def new_authorization_request(redirect_uri:, scopes: nil, state: nil, resource: nil)
      raise InvalidArgumentError, 'an authorization request needs the client_id of the app' if @client_id.to_s.empty?
      raise InvalidArgumentError, 'an authorization request needs a redirect_uri' if redirect_uri.to_s.empty?

      endpoint = @authorization_endpoint
      if endpoint.nil? || endpoint.to_s.empty?
        unless @base_url == Client::DEFAULT_BASE_URL
          raise InvalidArgumentError, "another server than #{Client::DEFAULT_BASE_URL} says where its sign-in page is: use #discover and #with_metadata"
        end

        endpoint = DEFAULT_AUTHORIZATION_URL
      end
      verifier = self.class.new_code_verifier
      state = SecureRandom.urlsafe_base64(24, false) if state.nil? || state.to_s.empty?
      query = { response_type: 'code', client_id: @client_id, redirect_uri: redirect_uri, state: state, code_challenge: self.class.code_challenge(verifier),
                code_challenge_method: 'S256' }
      query[:scope] = Array(scopes).join(' ') unless scopes.nil? || Array(scopes).empty?
      query[:resource] = resource unless resource.nil? || resource.to_s.empty?
      AuthorizationRequest.new(url: "#{endpoint}#{endpoint.include?('?') ? '&' : '?'}#{URI.encode_www_form(query)}", state: state, code_verifier: verifier)
    end

    # Trades the code for tokens. A code works once: using it again is an `invalid_grant` that also revokes what it issued. After a call
    # that ends without an answer, or with one that cannot be used (a proxy's 5xx, not JSON, too large), count the code as spent.
    #
    # @param code [String] from {OAuth.parse_callback}
    # @param redirect_uri [String] the one of the authorization request, exactly
    # @param code_verifier [String] the one of the {AuthorizationRequest}: 43 to 128 characters of `A-Z a-z 0-9 - . _ ~`
    # @param resource [String, nil] optional (RFC 8707), as in the request
    # @return [TokenSet]
    # @raise [InvalidArgumentError] before anything is sent
    # @raise [OAuthError]
    def exchange(code:, redirect_uri:, code_verifier:, resource: nil)
      raise InvalidArgumentError, 'an exchange needs the code and the redirect_uri' if code.to_s.empty? || redirect_uri.to_s.empty?
      raise InvalidArgumentError, 'the code verifier must be 43 to 128 characters of A-Z a-z 0-9 - . _ ~' unless VERIFIER_PATTERN.match?(code_verifier.to_s)

      form = [['grant_type', 'authorization_code'], ['code', code], ['redirect_uri', redirect_uri], ['code_verifier', code_verifier]]
      form << ['resource', resource] unless resource.nil? || resource.to_s.empty?
      token(form, nil)
    end

    # Renews the access token. The refresh token rotates: store the one in the result. A server that answers none keeps the old one valid, so
    # the result carries it. After a call that ends without an answer, or with one that cannot be used (a proxy's 5xx, not JSON, too
    # large), count the refresh token as spent.
    #
    # @param refresh_token [String]
    # @param scopes [Array<String>, nil] fewer scopes than the grant has; the new access token carries only those. A scope the grant never had is
    #   an `invalid_scope`
    # @param resource [String, nil]
    # @return [TokenSet]
    # @raise [InvalidArgumentError] before anything is sent
    # @raise [OAuthError]
    def refresh(refresh_token:, scopes: nil, resource: nil)
      raise InvalidArgumentError, 'a refresh needs the refresh_token' if refresh_token.to_s.empty?

      form = [['grant_type', 'refresh_token'], ['refresh_token', refresh_token]]
      form << ['scope', Array(scopes).join(' ')] unless scopes.nil? || Array(scopes).empty?
      form << ['resource', resource] unless resource.nil? || resource.to_s.empty?
      token(form, refresh_token.to_s)
    end

    # The secret is left out on purpose.
    def inspect
      "#<#{self.class.name} base_url=#{@base_url.inspect} client_id=#{@client_id.inspect} client_auth=#{@client_auth.inspect}>"
    end
    alias_method :to_s, :inspect

    private

    def checked_base_url(base_url)
      base_url = Client::DEFAULT_BASE_URL if base_url.nil?
      base_url = base_url.to_s.sub(%r{/+\z}, '')
      raise ConfigurationError, 'the base URL of the OAuth helpers must be an https address (http only for the machine you are on)' unless secure_address?(base_url)
      raise ConfigurationError, 'the base URL of the OAuth helpers must have no query or fragment' if base_url.match?(/[?#]/)

      base_url
    end

    # An endpoint that is nil (not named) stays nil; any other, an empty one included, is https, or http for the machine you are on.
    def checked_endpoint(url, name)
      return nil if url.nil?
      raise ConfigurationError, "the #{name} must be an https address (http only for the machine you are on)" unless secure_address?(url)

      url
    end

    # https, or http for `localhost`, `127.0.0.1` and `[::1]`: a token request carries secrets and must not cross a network in clear. No user
    # information (it would end up in an error text), no whitespace, control character or backslash (a parser may read the host another way).
    def secure_address?(url)
      return false if UNSAFE_ADDRESS.match?(url.to_s)

      uri = begin
        URI.parse(url.to_s)
      rescue URI::InvalidURIError
        nil
      end
      return false unless uri.is_a?(URI::HTTP) && !uri.host.to_s.empty? && uri.userinfo.nil?

      uri.scheme == 'https' || self.class.loopback_host?(uri.host)
    end

    def checked_client_auth(client_auth)
      method = client_auth.nil? || client_auth.to_s.empty? ? nil : client_auth.to_sym
      method ||= @client_secret.nil? ? :none : :client_secret_post
      raise ConfigurationError, "unknown client authentication method #{method}" unless CLIENT_AUTH_METHODS.include?(method)
      raise ConfigurationError, "the client authentication method #{method} needs a client secret" if method != :none && @client_secret.nil?

      method
    end

    # The strings of a list; anything else (a missing list, a non-string element) is left out.
    def strings(value)
      value.is_a?(Array) ? value.grep(String) : []
    end

    def string(value)
      value.is_a?(String) ? value : ''
    end

    def optional_string(value)
      value.is_a?(String) ? value : nil
    end

    def optional_integer(value)
      value.is_a?(Integer) ? value : nil
    end

    def token(form, previous_refresh)
      headers = {}
      case @client_auth
      when :client_secret_basic
        credentials = "#{form_escape(@client_id)}:#{form_escape(@client_secret)}"
        headers['Authorization'] = "Basic #{[credentials].pack('m0')}"
      when :client_secret_post
        form += [['client_id', @client_id.to_s], ['client_secret', @client_secret]]
      else
        form += [['client_id', @client_id.to_s]]
      end
      data = send_request(:post, @token_endpoint || "#{@base_url}/oauth/token", body: URI.encode_www_form(form),
                                                                                 content_type: 'application/x-www-form-urlencoded', headers: headers, secret: true)
      access_token = data['access_token']
      unless access_token.is_a?(String) && !access_token.empty?
        raise bad_answer('the token answer has no access_token', 200, secret: true)
      end

      # Only the access token is required: the code is spent, so a quirk of another field must not lose the tokens. A field of the wrong type is
      # as good as missing, an empty token type included. The one thing refused is a token of another type than bearer, which this SDK cannot use.
      token_type = data['token_type']
      token_type = nil unless token_type.is_a?(String) && !token_type.empty?
      unless token_type.nil? || token_type.casecmp?('bearer')
        raise bad_answer('the token answer is not a bearer token', 200, secret: true)
      end

      refresh_token = data['refresh_token'].is_a?(String) && !data['refresh_token'].empty? ? data['refresh_token'] : previous_refresh
      lifetime = lifetime_seconds(data['expires_in'])
      scopes = data['scope'].is_a?(String) ? data['scope'].split : []
      TokenSet.new(access_token: access_token, token_type: token_type || 'Bearer', refresh_token: refresh_token, scopes: scopes,
                   expires_at: lifetime && Time.now + lifetime)
    end

    # Seconds of the lifetime of an access token, from a number or a numeric string; nil (no expiry) when it is missing, not a number,
    # or NaN. A number that is zero or negative is a token that has expired already (now), not one that lasts for ever. A huge one is cut to
    # {MAX_SECONDS}.
    def lifetime_seconds(value)
      seconds = case value
                when Numeric then value
                when String then Float(value, exception: false)
                end
      return nil if seconds.nil? || seconds.to_f.nan?

      seconds.positive? ? [seconds, MAX_SECONDS].min : 0
    end

    # The encoding RFC 6749 section 2.3.1 asks for the Basic credentials: application/x-www-form-urlencoded, in UTF-8. A space is `+`, only
    # `A-Z a-z 0-9 - . _ ~` stay as they are, and every other byte is `%XX` in capitals. (`URI.encode_www_form_component` leaves `*` and encodes `~`.)
    def form_escape(value)
      value.to_s.b.gsub(/[^A-Za-z0-9\-._~ ]/n) { |byte| format('%%%02X', byte.ord) }.tr(' ', '+')
    end

    def get_json(url)
      send_request(:get, url)
    end

    # Sends the request without a bearer token, follows no redirect, and reads an answer of 2xx as a JSON object and any other as an {OAuthError}.
    # A failure to get an answer is a {ConnectionError} or a {TimeoutError}.
    def send_request(verb, url, body: nil, content_type: nil, headers: {}, secret: false)
      request_headers = { 'Accept' => 'application/json', 'User-Agent' => @user_agent }.merge(headers)
      request_headers['Content-Type'] = content_type unless content_type.nil?
      options = { method: verb, headers: request_headers, timeout: @timeout, followlocation: false, accept_encoding: 'gzip' }
      options[:body] = body unless body.nil?
      # A code and a refresh token work once, and libcurl sends a request again by itself when a connection it reused dies: a POST
      # gets a connection of its own, which is not kept.
      options.merge!(fresh_connect: true, forbid_reuse: true) unless verb == :get
      options[:proxy] = @proxy unless @proxy.nil?
      options[:cainfo] = @ca_file unless @ca_file.nil?
      request = Typhoeus::Request.new(url, options)

      received = String.new(encoding: Encoding::BINARY)
      too_large = false
      request.on_body do |chunk|
        if received.bytesize + chunk.bytesize > BODY_LIMIT
          too_large = true
          next :abort
        end
        received << chunk
        nil
      end
      response = @http_client ? @http_client.call(request) : request.run
      host = URI.parse(url).host.to_s
      raise_without_answer(response, host) unless too_large || (secret && whole_answer?(response, received))

      status = response.code.to_i
      answer = received.empty? ? response.body.to_s : received
      too_large ||= answer.bytesize > BODY_LIMIT
      raise bad_answer("the answer of #{host} is larger than the limit", status, secret: secret && status.between?(200, 299)) if too_large

      parse_answer(response, status, answer.dup.force_encoding(Encoding::UTF_8), host, secret)
    rescue URI::InvalidURIError
      # no cause: it can come from an `http_client:`, and repeats the address it could not read
      raise InvalidArgumentError, 'the OAuth endpoint is not an address', cause: nil
    end

    def parse_answer(response, status, answer, host, secret)
      parsed = begin
        JSON.parse(answer)
      rescue JSON::ParserError
        nil
      end
      return parsed if status.between?(200, 299) && parsed.is_a?(Hash)

      unless status.between?(200, 299)
        code = parsed.is_a?(Hash) ? parsed['error'] : nil
        if code.is_a?(String) && !code.empty?
          description = parsed['error_description']
          description = nil unless description.is_a?(String)
        else
          code = OAuthError::BAD_RESPONSE
          description = "#{host} answered #{status} with no OAuth error"
        end
        raise OAuthError.new(code: code, description: description, status: status, retry_after: self.class.send(:parse_retry_after, header(response, 'Retry-After')),
                             challenge: header(response, 'WWW-Authenticate'))
      end

      raise bad_answer("the answer of #{host} is not a JSON object", status, secret: secret)
    end

    # A success this cannot use. The tokens and the client secret of an answer are in no error (an {OAuthError} has no body, and no
    # parser's error is its cause); for those answers the message says so.
    def bad_answer(description, status, secret:)
      description = "#{description}. #{Transport::BODY_LEFT_OUT.chomp('.')}" if secret
      OAuthError.new(code: OAuthError::BAD_RESPONSE, description: description, status: status)
    end

    def header(response, name)
      found = (response.headers || {}).find { |key, _| key.to_s.casecmp?(name) }
      value = found && found[1]
      value.is_a?(Array) ? value.first : value
    end

    # What these answers hold is issued once, so a JSON object that arrived whole is kept when the connection breaks right after it.
    # One cut anywhere inside does not parse.
    def whole_answer?(response, received)
      response.code.to_i.between?(200, 299) && JSON.parse(received.dup.force_encoding(Encoding::UTF_8)).is_a?(Hash)
    rescue JSON::ParserError
      false
    end

    # A response with no status, or one cut short, is no answer: the same errors as for the API's calls (the caller decides what to do).
    def raise_without_answer(response, host)
      return unless response.code.to_i.zero? || (!response.return_code.nil? && response.return_code != :ok)

      error = if response.timed_out?
                TimeoutError.new("the OAuth request to #{host} timed out")
              else
                reason = response.return_message
                ConnectionError.new(reason.nil? ? "the OAuth request to #{host} failed" : "the OAuth request to #{host} failed: #{reason}")
              end
      error.return_code = response.return_code
      begin
        raise IOError, (response.return_message || response.return_code).to_s
      rescue IOError
        raise error
      end
    end
  end
end
