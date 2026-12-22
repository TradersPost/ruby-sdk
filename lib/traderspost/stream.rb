# frozen_string_literal: true

require 'json'
require 'openssl'
require 'socket'
require 'time'
require 'timeout'
require 'uri'
require 'traderspost/stream/events'

module TradersPost
  # `websocket-driver` is not installed. Streaming needs it; the REST client does not.
  class StreamDependencyError < ConfigurationError; end

  # The server ended a socket in a way that no reconnect fixes: close `4403` (access removed), `4400` (a protocol error) or `4409`
  # ({StreamReplacedError}).
  # `close_code` and `endpoint` say which. A failed session (an invalid or revoked token, a plan without streaming) raises the
  # {TradersPost::Error} subclass of its status instead.
  class StreamClosedError < Error
    attr_reader :close_code, :endpoint

    def initialize(message, close_code:, endpoint:)
      super(message)
      @close_code = close_code
      @endpoint = endpoint
    end
  end

  # A newer connection replaced this one (close `4409`). It ends the whole stream, both endpoints, unless `reconnect_replaced: true`:
  # two programs that reconnected would replace each other for ever.
  class StreamReplacedError < StreamClosedError; end

  # The server refused a subscription with an `error` message and no other subscription of the stream is accepted or waiting for an
  # answer, so nothing would ever arrive. `subscription_id` is the id the refused one was made with (`m1`, `t1`, or what {Stream#subscribe}
  # answered); `close_code` is nil, the server closed nothing.
  class StreamSubscriptionRefusedError < StreamClosedError
    attr_reader :subscription_id

    def initialize(message, subscription_id:, endpoint:)
      super(message, close_code: nil, endpoint: endpoint)
      @subscription_id = subscription_id
    end
  end

  # Real-time quotes, orders and positions over the two WebSocket endpoints of the API.
  #
  #   stream = client.stream(market: %w[AAPL MSFT], trading: true)
  #   stream.each do |event|
  #     case event
  #     when TradersPost::Stream::Quote then puts "#{event.symbol} #{event.bid} #{event.ask}"
  #     when TradersPost::Stream::OrderUpdate then puts "#{event.event} #{event.order&.id}"
  #     end
  #   end
  #
  # The stream opens one socket per endpoint you ask for, each on its own thread, with a new session (a new single-use ticket) for
  # every connection; endpoints that connect together share one session request. It subscribes after `hello`, pings every 20 seconds, treats 60 silent seconds as a dead socket, renews the session
  # before it ends, and reconnects with an exponential back-off and jitter, honouring `goodbye.reconnect_after_ms` and `Retry-After`.
  # No reconnect comes sooner than one second after the last attempt, whatever the server asks, and a server's wait only makes the
  # back-off longer. The back-off starts again after a connection that stayed up 30 seconds. An answer a repeat cannot change (a 4xx other
  # than 408 and 429, on the session or on the socket's handshake) ends the stream with that error; only a handshake refused with 401 gets
  # one more try with a fresh session (a second refusal in a row ends it). A failed renewal waits at least 30 s,
  # doubling, and honours `Retry-After` in full (up to an hour). Subscriptions are sent again after every reconnect.
  #
  # `each` yields every message as a struct (see {TradersPost::Stream} constants) and {Notice} and {Closed} events for what the client did.
  # A message this version does not know arrives as {Unknown} with its `raw` hash; a field it does not know is in `raw`.
  #
  # Close codes: `4400` and `4403` raise {StreamClosedError} from `each`, and `4409` (replaced by a newer connection) raises its subclass
  # {StreamReplacedError} (pass `reconnect_replaced: true` to reconnect instead); both end every endpoint. `4410` (idle) ends that
  # endpoint and the client does not reconnect it; anything else reconnects.
  # `each` returns when every endpoint has ended or after {#stop}. A subscription the server refuses is delivered as an {ErrorMessage}
  # while another one is accepted or waiting; when none is left, `each` raises {StreamSubscriptionRefusedError} after it.
  #
  # Backpressure: events wait in a queue of `buffer` items. With `overflow: :block` (the default) a full queue stops the socket thread
  # reading, so a consumer that is too slow is eventually closed by the server with `4509` and the stream reconnects. With
  # `overflow: :drop_oldest` the oldest queued event is dropped instead (counted by {#dropped}).
  #
  # A stream is used once. {#stop} is safe from any thread, can be called any number of times, and ends every thread and socket.
  # Tokens and tickets are never written to an error message or a {Notice}.
  class Stream
    include Enumerable

    SUBPROTOCOL = 'traderspost.v1'
    MONOTONIC = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    WALL = -> { Time.now }
    FATAL_CODES = [4400, 4403].freeze
    # The shortest wait before any reconnect, after a clean close or one right after connecting too: never a tight loop.
    MIN_RECONNECT_WAIT = 1.0
    # A connection that stayed up this long (seconds) starts the back-off again.
    STABLE_AFTER = 30
    # The soonest a session is renewed after it starts or is renewed (seconds).
    MIN_RENEW_WAIT = 10
    # The longest a renewal's back-off grows.
    MAX_RECONNECT_WAIT = 300
    # The longest wait the API can ask with `Retry-After` that is honored in full (a sanity cap: one hour).
    LONGEST_RETRY_AFTER = 3600
    # A session opened for one endpoint is shared with the other endpoint of the same stream when that one asks within this many seconds.
    SESSION_SHARE_WINDOW = 10
    SOCKET_ERRORS = [IOError, SystemCallError, SocketError, OpenSSL::SSL::SSLError, Timeout::Error].freeze

    # The line a Bundler user adds to the Gemfile (a gem cannot declare an optional dependency, so streaming's one is documented).
    DRIVER_GEMFILE_LINE = "gem 'websocket-driver', '~> 0.7'"

    # Loads `websocket-driver`, which is not a dependency of the gem: a program that only calls the REST API never needs it.
    # @raise [StreamDependencyError] naming the Gemfile line to add (or `gem install websocket-driver` without Bundler)
    def self.load_driver!
      require 'websocket/driver'
    rescue LoadError
      raise StreamDependencyError, "client.stream needs the websocket-driver gem, which the traderspost gem does not install. " \
                                   "Add this line to your Gemfile and run `bundle install`: #{DRIVER_GEMFILE_LINE} " \
                                   "(without Bundler: `gem install websocket-driver`)."
    end

    GATEWAY_SCHEMES = { 'ws' => 'ws', 'http' => 'ws', 'wss' => 'wss', 'https' => 'wss' }.freeze

    # The gateway the streams connect to, as `scheme://host[:port][/prefix]` (`wss://relay.internal:8443`, `wss://proxy.example/tp`; `http` and
    # `https` mean `ws` and `wss`): the argument, else nil (the address a session names). A path is the prefix of the session's own path
    # (`wss://proxy.example/tp` reaches `/tp/stream/market`), the way the path of the base URL is for REST; a trailing slash is dropped, so it
    # never makes a double one. Never read from the environment: a stray variable must not send a token to another server.
    # @raise [ConfigurationError] for a value with a query, a fragment, credentials, no host or another scheme
    def self.gateway_base(value = nil)
      text = value.to_s.strip.then { |item| item.empty? ? nil : item }
      return nil if text.nil?

      invalid = ConfigurationError.new("The gateway URL \"#{text}\" is not a ws, wss, http or https address with a host and no query, fragment or credentials.")
      uri = begin
        URI.parse(text)
      rescue URI::InvalidURIError
        raise invalid
      end
      scheme = GATEWAY_SCHEMES[uri.scheme.to_s.downcase]
      raise invalid if scheme.nil? || uri.host.to_s.empty? || uri.query || uri.fragment || uri.userinfo || uri.opaque

      port = uri.port && uri.port != uri.default_port ? ":#{uri.port}" : ''
      "#{scheme}://#{uri.host}#{port}#{uri.path.to_s.sub(%r{/+\z}, '')}"
    end

    # The address to connect to: the session's `url` with the scheme, host and port of `gateway` (from {gateway_base}) and the gateway's
    # path, if it has one, in front of the session's path; the query stays. The session's own address when there is no gateway.
    def self.move_to_gateway(url, gateway)
      return url if gateway.nil?

      moved = URI(url)
      "#{gateway}#{moved.path}#{moved.query ? "?#{moved.query}" : ''}"
    end

    # What went wrong, in words for a {Notice}: the API's own message for a {TradersPost::Error}, otherwise the exception's message, or
    # its class name when it has none. Never a ticket or a token.
    # An answer a repeat cannot change: a 4xx other than a request timeout (408) or too many requests (429).
    def self.final_status?(status)
      !status.nil? && status.between?(400, 499) && ![408, 429].include?(status)
    end

    def self.reason(error)
      text = error.message.to_s.strip.sub(/[.]+\z/, '')
      text.empty? ? error.class.name.to_s : text
    end

    # Opens the socket of one endpoint: plain TCP for `ws://`, TLS for `wss://`. The default of `socket_factory:`.
    # With `proxy:` (`http://[user:password@]host:port`) the socket is a tunnel the proxy opened with HTTP CONNECT; TLS runs inside it.
    def self.open_socket(uri, ca_file: nil, connect_timeout: 10, proxy: nil)
      port = uri.port || (uri.scheme == 'wss' ? 443 : 80)
      tcp = proxy ? tunnel(URI(proxy), uri.hostname, port, connect_timeout) : Socket.tcp(uri.hostname, port, connect_timeout: connect_timeout)
      return tcp unless uri.scheme == 'wss'

      context = OpenSSL::SSL::SSLContext.new
      context.set_params(verify_mode: OpenSSL::SSL::VERIFY_PEER)
      context.ca_file = ca_file if ca_file
      ssl = OpenSSL::SSL::SSLSocket.new(tcp, context)
      ssl.hostname = uri.hostname
      ssl.sync_close = true
      Timeout.timeout(connect_timeout) { ssl.connect }
      ssl.post_connection_check(uri.hostname)
      ssl
    rescue StandardError
      (ssl || tcp)&.close
      raise
    end

    # Asks the proxy for a tunnel to host:port and answers the connected socket.
    def self.tunnel(proxy, host, port, connect_timeout)
      socket = Socket.tcp(proxy.hostname, proxy.port || 80, connect_timeout: connect_timeout)
      request = +"CONNECT #{host}:#{port} HTTP/1.1\r\nHost: #{host}:#{port}\r\n"
      if proxy.user
        credentials = "#{URI.decode_www_form_component(proxy.user)}:#{URI.decode_www_form_component(proxy.password.to_s)}"
        request << "Proxy-Authorization: Basic #{[credentials].pack('m0')}\r\n"
      end
      socket.write("#{request}\r\n")
      head = read_proxy_answer(socket, connect_timeout)
      status = head[%r{\AHTTP/\d(?:\.\d)? (\d{3})}, 1]
      raise IOError, "the proxy refused the tunnel (HTTP #{status || 'unreadable answer'})" unless status == '200'

      socket
    rescue StandardError
      socket&.close
      raise
    end

    # One byte at a time, so nothing of the tunnelled connection is read here.
    def self.read_proxy_answer(socket, timeout)
      head = String.new(encoding: Encoding::BINARY)
      Timeout.timeout(timeout) do
        head << socket.readpartial(1) until head.end_with?("\r\n\r\n") || head.bytesize > 16_384
      end
      head
    end

    # The queue between the socket threads and the consumer.
    class EventQueue
      attr_reader :dropped

      def initialize(limit, overflow)
        @limit = limit
        @overflow = overflow
        @items = []
        @dropped = 0
        @closed = false
        @drain = true
        @mutex = Mutex.new
        @not_empty = ConditionVariable.new
        @not_full = ConditionVariable.new
      end

      # False when the queue was closed (the event is not kept).
      def push(item)
        @mutex.synchronize do
          loop do
            return false if @closed

            if @items.size < @limit
              break
            elsif @overflow == :drop_oldest
              @items.shift
              @dropped += 1
              break
            end
            @not_full.wait(@mutex)
          end
          @items << item
          @not_empty.signal
          true
        end
      end

      # The next event; nil once the queue is closed and (when draining) empty.
      def pop
        @mutex.synchronize do
          loop do
            return nil if @closed && !@drain
            unless @items.empty?
              item = @items.shift
              @not_full.signal
              return item
            end
            return nil if @closed

            @not_empty.wait(@mutex)
          end
        end
      end

      def close(drain:)
        @mutex.synchronize do
          @closed = true
          @drain &&= drain
          @not_empty.broadcast
          @not_full.broadcast
        end
      end
    end

    # The subscriptions of one endpoint: what to send after every `hello`, and what changed since the last tick of the socket.
    class Subscriptions
      def initialize(prefix, commands)
        @prefix = prefix
        @list = commands.to_h { |command| [command[:id], command] }
        @counter = commands.size
        @pending = []
        @accepted = {}
        @dead = {}
        @mutex = Mutex.new
      end

      def accepted(id)
        @mutex.synchronize { @accepted[id] = true if @list.key?(id) }
      end

      # True when the id was waiting for its answer, and is now refused.
      def refused(id)
        @mutex.synchronize do
          next false unless @list.key?(id) && !@accepted[id] && !@dead[id]

          @dead[id] = true
        end
      end

      # The server ended it itself.
      def ended(id)
        @mutex.synchronize { @dead[id] = true if @list.key?(id) }
      end

      # Whether one is accepted or may still be.
      def live?
        @mutex.synchronize { @list.keys.any? { |id| !@dead[id] } }
      end

      # The connection ended: each is sent again after the next hello.
      def disconnected
        @mutex.synchronize do
          @accepted.clear
          @dead.clear
        end
      end

      # The endpoint will not connect again.
      def close
        @mutex.synchronize { @list.clear }
      end

      # Builds a command with the next id (the block gets it) and queues it for the live socket. Answers the id.
      def add
        @mutex.synchronize do
          id = "#{@prefix}#{@counter + 1}"
          command = yield(id)
          @counter += 1
          @list[id] = command
          @pending << [:subscribe, command]
          id
        end
      end

      def remove(id)
        @mutex.synchronize do
          return false unless @list.delete(id)

          @pending << [:unsubscribe, id]
          true
        end
      end

      # Everything to subscribe to after a hello. What was queued before it is in the list already.
      def replay
        @mutex.synchronize do
          @pending.clear
          @list.values
        end
      end

      def take_pending
        @mutex.synchronize { @pending.shift(@pending.size) }
      end
    end

    # What one attempt to run an endpoint ended with.
    Result = Struct.new(:code, :reason, :retry_after, :goodbye_ms, :fatal, :refused_401, :hello, :error, keyword_init: true)

    # One socket: handshake, hello, subscribe, ping, silence check, renewal, close. Everything that writes runs on the one reader thread.
    class Connection
      def initialize(stream, name, endpoint, subprotocol, subscriptions)
        @stream = stream
        @name = name
        @endpoint = endpoint
        @subprotocol = subprotocol
        @subscriptions = subscriptions
        @subscription_ids = {}
        @unsubscribe_on_answer = {}
        @closed = nil
        @head = String.new(encoding: Encoding::BINARY)
        @head_done = false
        @retry_after = nil
        @goodbye_ms = nil
        @renew_at = nil
        @hello = false
        @counter = 0
      end

      def run
        uri = URI(Stream.move_to_gateway(@endpoint.url, @stream.gateway_url))
        io = @stream.socket_factory.call(uri, ca_file: @stream.ca_file, connect_timeout: @stream.connect_timeout, proxy: @stream.proxy)
        begin
          loop_on(io, uri)
        ensure
          begin
            io.close
          rescue StandardError
            nil
          end
        end
        if Stream.final_status?(@handshake_status)
          return Result.new(fatal: handshake_error(@handshake_status), refused_401: @handshake_status == 401)
        end

        Result.new(code: @closed.code, reason: @closed.reason, retry_after: @retry_after, goodbye_ms: @goodbye_ms, hello: @hello)
      rescue *SOCKET_ERRORS => e
        @stream.emit(Notice.new(endpoint: @name, kind: :connect_failed, message: "Could not connect to the #{@name} stream: #{Stream.reason(e)}."))
        Result.new(code: nil, retry_after: @retry_after)
      ensure
        @subscriptions.disconnected
      end

      private

      # The error of a handshake the gateway refused with a status no reconnect fixes (a bad ticket, a revoked token).
      def handshake_error(status)
        message = "the #{@name} stream refused the connection: HTTP #{status}"
        klass = { 401 => AuthenticationError, 402 => PermissionError, 403 => PermissionError }.fetch(status, TradersPost::Error)
        klass.new(message, status: status)
      end

      def loop_on(io, uri)
        driver = build_driver(io, uri)
        now = @stream.now
        @last_seen = now
        @last_ping = now
        driver.start
        until @closed
          close_politely(driver) if @stream.stopped? && @closing_at.nil?
          break if @closing_at && @stream.now - @closing_at > 2

          read(io, driver)
          timers(driver) unless @closed || @closing_at
        end
        @closed ||= Closed.new(endpoint: @name, code: 1006, reason: 'did not close', action: :reconnect)
      rescue *SOCKET_ERRORS => e
        @closed ||= Closed.new(endpoint: @name, code: 1006, reason: "#{e.class}: #{e.message}", action: :reconnect)
      end

      Wire = Struct.new(:url, :io) do
        def write(data)
          io.write(data)
        end
      end

      def build_driver(io, uri)
        driver = WebSocket::Driver.client(Wire.new(uri.to_s, io), protocols: [@subprotocol], max_length: 1 << 20)
        driver.set_header('Authorization', "Bearer #{@endpoint.ticket}")
        driver.on(:error) { |error| @closed ||= Closed.new(endpoint: @name, code: 1006, reason: error.message.to_s, action: :reconnect) }
        driver.on(:close) { |event| @closed ||= Closed.new(endpoint: @name, code: event.code, reason: event.reason.to_s, action: :reconnect) }
        driver.on(:message) { |event| received(driver, event.data) }
        driver
      end

      def close_politely(driver)
        @closing_at = @stream.now
        driver.close('bye', 1000)
      end

      def read(io, driver)
        ready = (io.respond_to?(:pending) && io.pending.positive?) || IO.select([io], nil, nil, @stream.poll_interval)
        return unless ready

        loop do
          chunk = io.read_nonblock(16_384, exception: false)
          if chunk.nil?
            @closed ||= Closed.new(endpoint: @name, code: 1006, reason: 'connection closed', action: :reconnect)
            return
          end
          return if chunk.is_a?(Symbol)

          @last_seen = @stream.now
          read_head(chunk)
          driver.parse(chunk)
          return if @closed
        end
      end

      # The handshake answer is read here too: the driver does not hand back a Retry-After.
      def read_head(chunk)
        return if @head_done

        @head << chunk.b
        index = @head.index("\r\n\r\n")
        @head_done = true if index || @head.bytesize > 16_384
        return unless index

        status = @head[/\AHTTP\/\d(?:\.\d)? (\d{3})/n, 1]
        @handshake_status = status.to_i if status
        value = @head[0, index][/^retry-after:[ \t]*(\d+(?:\.\d+)?)/i, 1]
        @retry_after = value.to_f if value
      end

      def received(driver, text)
        event = Parser.parse(@name, text)
        case event
        when Hello
          @hello = true
          @subscription_ids = {}
          @subscriptions.replay.each { |command| driver.text(JSON.generate(command)) }
          schedule_renewal(event.expires_at)
        when Subscribed
          answered(driver, event)
        when Reauthorized
          schedule_renewal(event.expires_at)
        when Unsubscribed
          ended = @subscription_ids.key(event.subscription_id)
          @subscriptions.ended(ended) if ended
        when Goodbye
          @goodbye_ms = event.reconnect_after_ms
        end
        refused = event.is_a?(ErrorMessage) && @subscriptions.refused(event.id)
        deliver(event)
        stop_if_nothing_is_left(event) if refused
      end

      def stop_if_nothing_is_left(error)
        return if @stream.subscribed?

        @stream.fail!(StreamSubscriptionRefusedError.new(
                        "the #{@name} stream: the subscription #{error.id} was refused with #{error.code}: #{error.message.to_s.sub(/\.\z/, '')}. No other subscription is live.",
                        subscription_id: error.id, endpoint: @name
                      ))
      end

      # A full buffer makes this wait for the consumer: that time is not the socket being silent.
      def deliver(event)
        started = @stream.now
        @stream.emit(event)
        @last_seen += @stream.now - started
      end

      def answered(driver, event)
        @subscriptions.accepted(event.id)
        @subscription_ids[event.id] = event.subscription_id
        send_unsubscribe(driver, event.id) if @unsubscribe_on_answer.delete(event.id)
      end

      def apply_pending(driver)
        @subscriptions.take_pending.each do |operation, value|
          if operation == :subscribe
            driver.text(JSON.generate(value))
          elsif @subscription_ids.key?(value)
            send_unsubscribe(driver, value)
          else
            @unsubscribe_on_answer[value] = true
          end
        end
      end

      def send_unsubscribe(driver, id)
        driver.text(JSON.generate(op: 'unsubscribe', id: next_id('u'), subscription_id: @subscription_ids.delete(id)))
      end

      def schedule_renewal(expires_at)
        @renew_failures = 0
        # `renew_before` seconds ahead of the end, but never sooner than half the time left or ten seconds from now: a session that lasts
        # less than `renew_before` (or a client clock that runs ahead) must not be renewed in a loop.
        @renew_at = begin
          now = @stream.wall.call
          left = Time.parse(expires_at) - now
          now + [left - @stream.renew_before, left / 2, MIN_RENEW_WAIT].max
        rescue ArgumentError, TypeError
          nil
        end
      end

      def timers(driver)
        now = @stream.now
        if now - @last_seen > @stream.silence_limit
          @stream.emit(Notice.new(endpoint: @name, kind: :silent, message: "Nothing arrived on the #{@name} stream for #{@stream.silence_limit} seconds, so the socket is closed."))
          @closed = Closed.new(endpoint: @name, code: 1006, reason: 'silent', action: :reconnect)
          return
        end
        return unless @hello

        if now - @last_ping >= @stream.ping_interval
          @last_ping = now
          driver.text(JSON.generate(op: 'ping', id: next_id('p')))
        end
        apply_pending(driver)
        renew(driver) if @renew_at && @stream.wall.call >= @renew_at
      end

      def renew(driver)
        @renew_at = nil
        session = @stream.session_for(@name)
        ticket = session.endpoints&.public_send(@name)&.ticket
        driver.text(JSON.generate(op: 'reauthorize', id: next_id('r'), ticket: ticket)) if ticket
      rescue TradersPost::Error => e
        # An answer a repeat cannot change ends the renewals: the session runs out and the reconnect meets the same answer and stops.
        # Otherwise the next try waits what the API asked, and at least a back-off of 30 s, doubling to 5 minutes.
        unless Stream.final_status?(e.status)
          @renew_failures = (@renew_failures || 0) + 1
          @renew_at = @stream.wall.call + [[30 * (2**(@renew_failures - 1)), MAX_RECONNECT_WAIT].min, [e.retry_after.to_f, LONGEST_RETRY_AFTER].min].max
        end
        deliver(Notice.new(endpoint: @name, kind: :renew_failed, message: "The session could not be renewed: #{Stream.reason(e)}.", error: e))
      end

      def next_id(prefix)
        @counter += 1
        "#{prefix}#{@counter}"
      end
    end

    # One endpoint for good: session, connection, close code policy, back-off.
    class Runner
      attr_reader :subscriptions

      def initialize(stream, name, subscriptions)
        @stream = stream
        @name = name
        @subscriptions = subscriptions
      end

      def run
        attempt = 0
        refused = 0
        @greeted = false # some connection of this endpoint has said hello
        until @stream.stopped?
          started = @stream.now
          result = attempt_once
          break if @stream.stopped?

          @greeted = true if result.hello
          refused = 0 if result.hello
          # A refused handshake of 401 may be a ticket that ran out: one more try with a fresh session, a second refusal in a row ends it.
          if result.refused_401 && refused.zero?
            refused += 1
            result = Result.new(retry_after: result.retry_after, error: result.error)
          end
          break if finish?(result)

          attempt = 0 if @stream.now - started > STABLE_AFTER
          attempt += 1
          if @stream.max_attempts && attempt > @stream.max_attempts
            @stream.fail!(ConnectionError.new("the #{@name} stream could not stay connected after #{@stream.max_attempts} attempts"))
            break
          end
          wait = delay(result, attempt - 1)
          @stream.emit(Notice.new(endpoint: @name, kind: :reconnecting, message: "Reconnecting to the #{@name} stream in #{wait.round(2)} seconds.", wait: wait, attempt: attempt, error: result.error))
          @stream.pause(wait)
        end
      rescue StandardError => e
        @stream.fail!(e)
      ensure
        @stream.runner_done
      end

      private

      def attempt_once
        session = @stream.session_for(@name)
        endpoint = session.endpoints&.public_send(@name)
        if endpoint.nil?
          return Result.new(fatal: ConfigurationError.new(missing_endpoint_message))
        end

        Connection.new(@stream, @name, endpoint, session.subprotocol || SUBPROTOCOL, @subscriptions).run
      rescue TradersPost::Error => e
        # a provider that fails a stream that never connected ends it: once connected it is retried, like any other failure to connect
        return Result.new(fatal: e) if Stream.final_status?(e.status) || (!@greeted && e.is_a?(TokenProviderError))

        @stream.emit(Notice.new(endpoint: @name, kind: :session_failed, message: "A new session could not be opened: #{Stream.reason(e)}.", error: e))
        Result.new(retry_after: e.retry_after, error: e)
      end

      # The session has no address for this endpoint. For `trading` that is a token without `stream:trading`, or a session none of whose
      # accounts carries orders and positions (TradersPost Paper carries quotes only, a broker's own paper account streams orders);
      # for `market` it is a token without `stream:market`.
      def missing_endpoint_message
        if @name == :trading
          'the session has no trading endpoint, so orders and positions cannot be streamed: the token lacks the stream:trading scope, or none ' \
            'of its accounts carries orders and positions (a TradersPost Paper account carries quotes only; a broker\'s own paper account ' \
            'streams orders). Follow orders and positions with orders.list and positions.list instead, or ask for market: only'
        else
          "the session has no #{@name} endpoint: the token needs the stream:#{@name} scope"
        end
      end

      # True when the endpoint ends instead of reconnecting.
      def finish?(result)
        if result.fatal
          @stream.fail!(result.fatal)
          return true
        end
        code = result.code
        return false if code.nil?

        action = action_for(code)
        @subscriptions.close if action == :stop
        @stream.emit(Closed.new(endpoint: @name, code: code, reason: result.reason, action: action))
        if action == :fatal
          error = code == 4409 ? StreamReplacedError : StreamClosedError
          @stream.fail!(error.new("the #{@name} stream was closed by the server with #{code} (#{result.reason})", close_code: code, endpoint: @name))
        end
        action != :reconnect
      end

      def action_for(code)
        return :fatal if FATAL_CODES.include?(code)
        return :stop if code == 4410
        return(@stream.reconnect_replaced ? :reconnect : :fatal) if code == 4409

        :reconnect
      end

      # The back-off (1, 2, 4, ... up to 30 seconds, plus jitter) is the floor; what the server asked (`goodbye.reconnect_after_ms`, or
      # `Retry-After` in full, up to an hour) can only make it longer. So a `reconnect_after_ms` of 0, a `Retry-After: 0` or a socket that closes
      # right after it opened never gives a tight loop.
      def delay(result, attempt)
        backoff = [MIN_RECONNECT_WAIT, [30, 2**attempt].min + @stream.jitter.call].max
        asked = if result.goodbye_ms
                  seconds = result.goodbye_ms / 1000.0
                  seconds + (seconds * 1.5 * @stream.jitter.call)
                elsif result.retry_after
                  [result.retry_after, LONGEST_RETRY_AFTER].min
                else
                  0
                end
        [backoff, asked].max
      end
    end

    attr_reader :ca_file, :connect_timeout, :poll_interval, :renew_before, :silence_limit, :ping_interval,
                :max_attempts, :reconnect_replaced, :jitter, :socket_factory, :wall, :proxy, :gateway_url

    # @param client [TradersPost::Client]
    # @param market [Array<String>, Hash, nil] symbols to follow, or `{ symbols:, sources:, accounts:, min_interval_ms: }`
    # @param trading [true, Hash, nil] `true` for orders and positions of every account, or `{ channels:, accounts:, asset_classes:, events: }`
    # @param buffer [Integer] events held between the sockets and the consumer
    # @param overflow [:block, :drop_oldest] what a full buffer does
    # @param reconnect_replaced [Boolean] reconnect after close `4409`, which another connection of yours caused, instead of raising {StreamReplacedError}
    # @param ping_interval [Numeric] seconds between pings
    # @param silence_limit [Numeric] seconds without any data before a socket is dropped and reconnected
    # @param renew_before [Numeric] seconds before the session ends to send `reauthorize`
    # @param max_attempts [Integer, nil] consecutive failed reconnects before {TradersPost::ConnectionError}; nil never gives up
    # @param ca_file [String, nil] PEM bundle for a private CA
    # @param proxy [String, nil] an HTTP proxy, `http://[user:password@]host:port`, the sockets tunnel through with CONNECT
    # @param gateway_url [String, nil] connect to this gateway (`wss://relay.internal:8443`, `wss://proxy.example/tp`) instead of the address a
    #   session names: its scheme, host and port replace the session's and its path, if any, is a prefix of the session's path; the session's
    #   own address when omitted (never read from the environment)
    # @param socket_factory [#call, nil] `(uri, ca_file:, connect_timeout:, proxy:)` returns an IO; for tests
    # @param clock [#call, nil] monotonic seconds; for tests
    # @param wall_clock [#call, nil] the current `Time`; for tests
    # @param sleeper [#call, nil] called with the seconds of a back-off instead of waiting; for tests
    # @param jitter [#call, nil] a number in 0...1; for tests
    # @param poll_interval [Numeric] seconds a socket waits for data before it checks the timers and `stop`
    def initialize(client, market: nil, trading: nil, buffer: 1000, overflow: :block, reconnect_replaced: false, ping_interval: 20,
                   silence_limit: 60, renew_before: 180, max_attempts: nil, ca_file: nil, connect_timeout: 10, proxy: nil,
                   gateway_url: nil, socket_factory: nil, clock: nil, wall_clock: nil, sleeper: nil, jitter: nil, poll_interval: 0.25)
      raise InvalidArgumentError, 'overflow must be :block or :drop_oldest' unless %i[block drop_oldest].include?(overflow)
      raise InvalidArgumentError, 'buffer must be a positive Integer' unless buffer.is_a?(Integer) && buffer.positive?

      commands = { market: market_command(market, 'm1'), trading: trading_command(trading, 't1') }.compact
      raise InvalidArgumentError, 'ask for at least one stream: market: (symbols) or trading: true' if commands.empty?

      @runners = commands.to_h { |name, command| [name, Runner.new(self, name, Subscriptions.new(name == :market ? 'm' : 't', [command]))] }

      @gateway_url = Stream.gateway_base(gateway_url)
      Stream.load_driver!
      @client = client
      @queue = EventQueue.new(buffer, overflow)
      @reconnect_replaced = reconnect_replaced
      @session_mutex = Mutex.new
      @shared_session = nil
      @ping_interval = ping_interval
      @silence_limit = silence_limit
      @renew_before = renew_before
      @max_attempts = max_attempts
      @ca_file = ca_file
      @proxy = proxy
      @connect_timeout = connect_timeout
      @socket_factory = socket_factory || Stream.method(:open_socket)
      @clock = clock || MONOTONIC
      @wall = wall_clock || WALL
      @sleeper = sleeper
      @jitter = jitter || -> { rand }
      @poll_interval = poll_interval
      @mutex = Mutex.new
      @cv = ConditionVariable.new
      @stopped = false
      @started = false
      @running = 0
      @error = nil
      @threads = []
    end

    # Yields every event until the stream ends. Without a block, an Enumerator. Starts the sockets on the first call; leaving the block
    # (`break`, an exception) stops the stream.
    # @raise [StreamClosedError, TradersPost::Error] a close that no reconnect fixes, or a session the API refused
    def each
      return enum_for(:each) unless block_given?

      begin
        start
        while (event = @queue.pop)
          yield event
        end
        raise @error if @error

        self
      ensure
        stop
      end
    end

    # Ends every socket and thread. Safe from any thread, and safe to call again.
    def stop
      @mutex.synchronize do
        @stopped = true
        @cv.broadcast
      end
      @queue.close(drain: false)
      threads = @mutex.synchronize { @threads.dup }
      threads.each do |thread|
        next if thread == Thread.current

        thread.kill unless thread.join(5)
      end
      nil
    end
    alias close stop

    def stopped?
      @stopped
    end

    # How many events `overflow: :drop_oldest` dropped.
    def dropped
      @queue.dropped
    end

    def inspect
      "#<#{self.class.name} endpoints=#{@runners.keys.inspect} stopped=#{@stopped}>"
    end

    # Adds a subscription while the stream runs (or before it starts). It is sent on the live socket within one poll interval and
    # again after every reconnect. `spec` is what `market:` or `trading:` take. Answers the id the server echoes in `Subscribed`.
    # @param endpoint [:market, :trading] one the stream was built with
    # @return [String] the id to pass to {#unsubscribe}
    def subscribe(endpoint, spec = true)
      runner = runner_for(endpoint)
      raise InvalidArgumentError, 'the stream is stopped' if @stopped

      runner.subscriptions.add do |id|
        endpoint.to_sym == :market ? market_command(spec, id) : trading_command(spec, id)
      end
    end

    # Ends a subscription made with {#subscribe}, or the one `market:` or `trading:` started with (`m1`, `t1`).
    # @return [Boolean] false when the id is not a subscription of this stream
    def unsubscribe(id)
      @runners.each_value.any? { |runner| runner.subscriptions.remove(id.to_s) }
    end

    # --- used by the connection threads ---

    def now
      @clock.call
    end

    def emit(event)
      @queue.push(event)
    end

    # Whether any subscription of any endpoint is accepted or waiting for its answer.
    def subscribed?
      @runners.each_value.any? { |runner| runner.subscriptions.live? }
    end

    # The session for an endpoint: one request for the stream. A session holds a ticket for each endpoint, so the second endpoint asking
    # within {SESSION_SHARE_WINDOW} seconds of the first (the start, a renewal at the same time, a gateway restart) uses the same
    # session; a ticket is used once, so an endpoint that comes back later opens its own.
    def session_for(name)
      @session_mutex.synchronize do
        shared = @shared_session
        if shared && !shared[:taken].include?(name) && now - shared[:at] <= SESSION_SHARE_WINDOW
          shared[:taken] << name
          return shared[:session]
        end

        session = @client.streaming.open
        @shared_session = { session: session, at: now, taken: [name] }
        session
      end
    end

    # Waits, and wakes at once on {#stop}.
    def pause(seconds)
      return @sleeper.call(seconds) if @sleeper

      deadline = MONOTONIC.call + seconds
      @mutex.synchronize do
        until @stopped
          left = deadline - MONOTONIC.call
          break if left <= 0

          @cv.wait(@mutex, left)
        end
      end
    end

    def fail!(error)
      @mutex.synchronize do
        @error ||= error
        @stopped = true
        @cv.broadcast
      end
      @queue.close(drain: true)
    end

    def runner_done
      last = @mutex.synchronize { (@running -= 1).zero? }
      @queue.close(drain: true) if last
    end

    private

    def start
      @mutex.synchronize do
        raise InvalidArgumentError, 'a stream is used once: build a new one with client.stream' if @started || @stopped

        @started = true
        @running = @runners.size
        @threads = @runners.values.map do |runner|
          Thread.new do
            Thread.current.report_on_exception = false
            runner.run
          end
        end
      end
    end

    def runner_for(endpoint)
      @runners.fetch(endpoint.to_sym) { raise InvalidArgumentError, "this stream has no #{endpoint} endpoint: build it with #{endpoint}: or #{endpoint}: true" }
    end

    def market_command(spec, id)
      return nil if spec.nil? || spec == false

      spec = { symbols: spec } if spec.is_a?(Array)
      raise InvalidArgumentError, 'market: takes an Array of symbols or a Hash' unless spec.is_a?(Hash)

      spec = spec.transform_keys(&:to_sym)
      raise InvalidArgumentError, 'market: needs symbols: or sources:' if Array(spec[:symbols]).empty? && Array(spec[:sources]).empty?

      subscribe_command(id, %w[quotes], spec, %i[symbols sources accounts min_interval_ms])
    end

    def trading_command(spec, id)
      return nil if spec.nil? || spec == false

      spec = {} if spec == true
      raise InvalidArgumentError, 'trading: takes true or a Hash' unless spec.is_a?(Hash)

      spec = spec.transform_keys(&:to_sym)
      subscribe_command(id, Array(spec[:channels] || %w[orders positions]).map(&:to_s), spec, %i[accounts asset_classes events])
    end

    def subscribe_command(id, channels, spec, keys)
      command = { op: 'subscribe', id: id, channels: channels }
      keys.each { |key| command[key] = spec[key] unless spec[key].nil? }
      command
    end
  end
end
