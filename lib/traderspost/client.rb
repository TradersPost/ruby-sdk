# frozen_string_literal: true

require 'uri'

module TradersPost
  # The TradersPost API: `TradersPost::Client.new(token)`, then one reader per group of operations (`client.strategies.list`).
  #
  # A client holds no state a call changes, so one instance is shared by every thread of a program.
  #
  # The client never retries a call: a failure raises a {TradersPost::Error} with everything needed to decide (status, headers, body,
  # `retry_after`, `idempotency_key`), and the caller repeats the call or not.
  class Client
    include RedactedJson

    DEFAULT_BASE_URL = 'https://api.traderspost.io'
    DEFAULT_TIMEOUT = 30

    # A client for another environment, configured from the environment: `TRADERSPOST_TOKEN`, `TRADERSPOST_BASE_URL` and
    # `TRADERSPOST_GATEWAY_URL`, and nothing else. An argument given here wins over its variable, and an empty variable counts as unset.
    #
    # For development, tests and the CI of your own app. A customer-facing app uses {#initialize}, which never reads the two URLs, so a
    # stray variable cannot send a token to another server.
    #
    #   client = TradersPost::Client.from_env                     # TRADERSPOST_BASE_URL=https://api.dev.example
    #   client = TradersPost::Client.from_env(ca_file: 'dev-ca.pem')
    #
    # @param token [String, nil] instead of `TRADERSPOST_TOKEN`
    # @param base_url [String, nil] instead of `TRADERSPOST_BASE_URL`
    # @param gateway_url [String, nil] instead of `TRADERSPOST_GATEWAY_URL`
    # @param options the other options of {#initialize}
    # @return [Client]
    def self.from_env(token: nil, base_url: nil, gateway_url: nil, **options)
      set = lambda do |value, variable|
        value = ENV.fetch(variable, nil) if value.nil?
        value.nil? || value.to_s.strip.empty? ? nil : value
      end

      token = set.call(token, 'TRADERSPOST_TOKEN') if options[:token_provider].nil?
      new(token, base_url: set.call(base_url, 'TRADERSPOST_BASE_URL'),
                                                gateway_url: set.call(gateway_url, 'TRADERSPOST_GATEWAY_URL'), **options)
    end

    # @param token [String, nil] a personal API token or an OAuth access token; `ENV['TRADERSPOST_TOKEN']` when omitted. Not together with
    #   `token_provider:`
    # @param token_provider [#call, nil] returns the current access token, in place of `token`: called before every request and before every
    #   streaming session is opened, and never cached. It does not refresh anything by itself
    # @param base_url [String, nil] the API's address, for a test server; the production API when omitted. It is never read from the
    #   environment, so a stray variable cannot point a real token at another server
    # @param timeout [Numeric] seconds a call may take, in total: finite and positive, and taken as 86400 at most.
    #   Opening the connection gets 80% of it, 10 seconds at most
    # @param http_client [#call, nil] sends a prepared `Typhoeus::Request` and answers a `Typhoeus::Response`: a stub in a test, or
    #   `->(request) { request.run }` with your own hooks. The default runs the request. Since yours may try more than once, a write it
    #   answers without a status is of unknown outcome, never "not sent".
    # @param user_agent [String, nil] appended to the User-Agent of every request
    # @param ca_file [String, nil] a PEM bundle of certificate authorities to trust, for a private CA; streams trust it too
    # @param proxy [String, nil] a proxy as libcurl reads one, `[scheme://][user:password@]host[:port]` (http, https, socks4, socks5...); streams take an `http://` one only;
    #   `''` uses none at all, not even one of the environment
    # @param gateway_url [String, nil] streams only: connect to this WebSocket gateway (`wss://relay.internal:8443`, or with a path,
    #   `wss://proxy.example/tp`) instead of the address a session names; its scheme, host and port replace the session's, and its path is kept
    #   as a prefix of the session's path, the way the path of `base_url` is for REST (`http` and `https` mean `ws` and `wss`). The session's own
    #   address when omitted (never read from the environment). REST calls still go to `base_url`.
    # @raise [ConfigurationError] when there is no token, both a token and a provider, or an option is out of range
    def initialize(token = nil, base_url: nil, timeout: DEFAULT_TIMEOUT, http_client: nil, user_agent: nil,
                   ca_file: nil, proxy: nil, gateway_url: nil, token_provider: nil)
      raise ConfigurationError, 'pass a token or a token_provider, not both' unless token.nil? || token_provider.nil?
      raise ConfigurationError, 'token_provider must respond to #call' unless token_provider.nil? || token_provider.respond_to?(:call)

      if token_provider.nil?
        token = ENV.fetch('TRADERSPOST_TOKEN', nil) if token.nil?
        raise ConfigurationError, 'a token is required: pass one to TradersPost::Client.new or set TRADERSPOST_TOKEN' if token.nil? || token.to_s.b.strip.empty?
        # A token read from a file ends in a line break. One inside it is refused: the HTTP library's error would print the token.
        token = token.to_s.b.strip
        unless TokenSource.sendable?(token)
          raise ConfigurationError, 'the API token holds a line break, a control character or a character outside ASCII, so it cannot be sent'
        end

        token.force_encoding(Encoding::UTF_8)
      end
      ca_file = CaFile.check(ca_file)
      raise ConfigurationError, 'timeout must be a finite, positive number of seconds' unless RequestOptions.timeout?(timeout)
      raise ConfigurationError, 'http_client must respond to #call' unless http_client.nil? || http_client.respond_to?(:call)

      base_url = [base_url, DEFAULT_BASE_URL].find { |url| !url.nil? && !url.to_s.empty? }
      uri = begin
        URI(base_url)
      rescue URI::InvalidURIError
        nil
      end
      raise ConfigurationError, 'base_url must be an http or https address' unless uri.is_a?(URI::HTTP) && uri.host
      # they would not be sent: the token is what authenticates
      raise ConfigurationError, 'base_url must have no user or password' if uri.userinfo
      # paths are appended to it, so either would be silently left out
      raise ConfigurationError, 'base_url must have no query or fragment' if uri.query || uri.fragment

      configuration = Configuration.new
      configuration.scheme = uri.scheme
      configuration.host = uri.port == uri.default_port ? uri.host : "#{uri.host}:#{uri.port}"
      configuration.base_path = uri.path
      configuration.access_token = token unless token.nil?
      configuration.timeout = [timeout, RequestOptions::MAX_TIMEOUT].min
      configuration.ssl_ca_cert = ca_file unless ca_file.nil?

      agent = HeaderValue.user_agent(user_agent)
      @base_url = base_url
      @ca_file = ca_file
      @proxy = ProxyAddress.check(proxy)
      @gateway_url = Stream.gateway_base(gateway_url)

      register_resources(
        Transport.new(configuration, http_client: http_client, user_agent: agent, proxy: @proxy,
                                     token_source: token_provider && TokenSource.new(token_provider))
      )
    end

    # The same client, answering a {Response} (the result in `data`, with `status`, `headers`, `request_id`, `retry_after` and
    # `idempotent_replayed?`) instead of the bare result: `client.with_response.orders.create(id, order)`.
    # The `*_all` enumerators answer their items as before.
    def with_response
      ResponseClient.new(self, @resource_names)
    end

    # Real-time quotes, orders and positions over WebSockets. Needs the `websocket-driver` gem. See {TradersPost::Stream}.
    #
    #   client.stream(market: %w[AAPL MSFT], trading: true).each { |event| puts event.class }
    #
    # @param gateway_url [String, nil] (in `options`) another gateway for this stream only; see {#initialize}
    # @param market [Array<String>, Hash, nil] the symbols to follow
    # @param trading [true, Hash, nil] `true` for orders and positions
    # @return [TradersPost::Stream]
    def stream(market: nil, trading: nil, **options)
      Stream.new(self, market: market, trading: trading, **{ ca_file: @ca_file, proxy: @proxy, gateway_url: @gateway_url }.merge(options))
    end

    # The token is left out on purpose.
    def inspect
      "#<#{self.class.name} base_url=#{@base_url.inspect}>"
    end
  end
end
