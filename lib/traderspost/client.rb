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

      new(set.call(token, 'TRADERSPOST_TOKEN'), base_url: set.call(base_url, 'TRADERSPOST_BASE_URL'),
                                                gateway_url: set.call(gateway_url, 'TRADERSPOST_GATEWAY_URL'), **options)
    end

    # @param token [String, nil] a personal API token or an OAuth access token; `ENV['TRADERSPOST_TOKEN']` when omitted
    # @param base_url [String, nil] the API's address, for a test server; the production API when omitted. It is never read from the
    #   environment, so a stray variable cannot point a real token at another server
    # @param timeout [Numeric] seconds a call may take, in total
    # @param http_client [#call, nil] sends a prepared `Typhoeus::Request` and answers a `Typhoeus::Response`: a stub in a test, or
    #   `->(request) { request.run }` with your own hooks. The default runs the request.
    # @param user_agent [String, nil] appended to the User-Agent of every request
    # @param ca_file [String, nil] a PEM bundle of certificate authorities to trust, for a private CA
    # @param proxy [String, nil] an HTTP proxy, `http://host:port`
    # @param verify_ssl [Boolean] false turns the TLS checks off: for a test server, never in production
    # @param gateway_url [String, nil] streams only: connect to this WebSocket gateway (`wss://relay.internal:8443`) instead of the address a
    #   session names; its scheme, host and port replace the session's and the path stays (`http` and `https` mean `ws` and `wss`).
    #   the session's own address when omitted (never read from the environment). REST calls still go to `base_url`.
    # @raise [ConfigurationError] when there is no token, or an option is out of range
    def initialize(token = nil, base_url: nil, timeout: DEFAULT_TIMEOUT, http_client: nil, user_agent: nil,
                   ca_file: nil, proxy: nil, verify_ssl: true, gateway_url: nil)
      token = ENV.fetch('TRADERSPOST_TOKEN', nil) if token.nil?
      raise ConfigurationError, 'a token is required: pass one to TradersPost::Client.new or set TRADERSPOST_TOKEN' if token.nil? || token.to_s.strip.empty?
      raise ConfigurationError, 'timeout must be a positive number of seconds' unless timeout.is_a?(Numeric) && timeout.positive?
      raise ConfigurationError, 'http_client must respond to #call' unless http_client.nil? || http_client.respond_to?(:call)

      base_url = [base_url, DEFAULT_BASE_URL].find { |url| !url.nil? && !url.to_s.empty? }
      uri = begin
        URI(base_url)
      rescue URI::InvalidURIError
        nil
      end
      raise ConfigurationError, 'base_url must be an http or https address' unless uri.is_a?(URI::HTTP) && uri.host

      configuration = Configuration.new
      configuration.scheme = uri.scheme
      configuration.host = uri.port == uri.default_port ? uri.host : "#{uri.host}:#{uri.port}"
      configuration.base_path = uri.path
      configuration.access_token = token.to_s
      configuration.timeout = timeout
      configuration.ssl_ca_cert = ca_file unless ca_file.nil?
      configuration.verify_ssl = verify_ssl
      configuration.verify_ssl_host = verify_ssl

      agent = "traderspost-ruby/#{VERSION}"
      agent = "#{agent} #{user_agent}" unless user_agent.nil? || user_agent.to_s.empty?
      @base_url = base_url
      @ca_file = ca_file
      @verify_ssl = verify_ssl
      @proxy = proxy
      @gateway_url = Stream.gateway_origin(gateway_url)

      register_resources(
        Transport.new(configuration, http_client: http_client, user_agent: agent, proxy: proxy)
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
      Stream.new(self, market: market, trading: trading, **{ ca_file: @ca_file, verify_ssl: @verify_ssl, proxy: @proxy, gateway_url: @gateway_url }.merge(options))
    end

    # The token is left out on purpose.
    def inspect
      "#<#{self.class.name} base_url=#{@base_url.inspect}>"
    end
  end
end
