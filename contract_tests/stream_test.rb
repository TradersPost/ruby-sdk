# frozen_string_literal: true

# Streaming tests: the stream against a fake gateway on a loopback socket. No network, no real time except short polls.
# Needs the websocket-driver gem. Run: ruby -I lib -I contract_tests contract_tests/stream_test.rb
require 'fileutils'
require 'json'
require 'minitest/autorun'
require 'openssl'
require 'tmpdir'
require 'socket'
require 'time'
require 'timeout'
require 'traderspost'

begin
  require 'websocket/driver'
rescue LoadError
  warn 'websocket-driver is not installed: the streaming tests are skipped'
  exit 0
end

# The frames of the real gateway every SDK is tested against (`fixtures/real_frames.json`, the same file in each, from `contract/real-frames.json`): per
# entry the frame, its endpoint and the facts every SDK asserts about it (`expect`). The fake gateway replays them.
SHARED_FRAMES = JSON.parse(File.read(File.expand_path('fixtures/real_frames.json', __dir__)))['frames'].freeze
REAL_FRAMES = SHARED_FRAMES.map { |entry| entry['frame'] }.freeze

# A gateway on 127.0.0.1 whose behaviour is chosen by the ticket's prefix.
# A TradersPost Paper connection account: it carries quotes only, so a session with only this account has no trading endpoint.
PAPER_ACCOUNT = { connection_account_id: 'paper-1', mode: 'paper', broker_slug: 'traderspost', platform_broker_slug: 'traderspost',
                  name: 'TradersPost Paper', channels: ['quotes'] }.freeze

class FakeGateway
  Wire = Struct.new(:url, :io) do
    def write(data)
      io.write(data)
    end
  end
  Entry = Struct.new(:kind, :ticket, :value)

  attr_reader :port, :log

  def initialize(expires_in: 900)
    @server = TCPServer.new('127.0.0.1', 0)
    @port = @server.addr[1]
    @log = []
    @mutex = Mutex.new
    @expires_in = expires_in
    @conns = []
    @acceptor = Thread.new { accept_loop }
  end

  def url(path = 'market') = "ws://127.0.0.1:#{@port}/stream/#{path}"

  def entries(kind) = @mutex.synchronize { @log.select { |e| e.kind == kind } }

  def received(op) = entries(:recv).select { |e| e.value['op'] == op }

  def stop
    @server.close
    @conns.each do |io|
      io.close
    rescue StandardError
      nil
    end
    @acceptor.join(2)
  end

  private

  def record(kind, ticket, value = nil) = @mutex.synchronize { @log << Entry.new(kind, ticket, value) }

  def accept_loop
    loop do
      io = @server.accept
      @conns << io
      Thread.new(io) { |conn| serve(conn) }
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def serve(io)
    state = { ticket: nil, lock: Mutex.new }
    driver = WebSocket::Driver.server(Wire.new('ws://x', io), protocols: ['traderspost.v1'])
    driver.on(:connect) { connected(driver, io, state) }
    driver.on(:open) { opened(driver, state) }
    driver.on(:message) { |event| messaged(driver, state, JSON.parse(event.data)) }
    driver.on(:close) { record(:closed, state[:ticket], nil) }
    driver.parse(io.readpartial(16_384)) until io.closed?
  rescue IOError, SystemCallError
    nil
  end

  def connected(driver, io, state)
    state[:ticket] = driver.env['HTTP_AUTHORIZATION'].to_s.sub(/\ABearer /, '')
    record(:handshake, state[:ticket], driver.env['HTTP_SEC_WEBSOCKET_PROTOCOL'])
    record(:path, state[:ticket], driver.env['PATH_INFO'].to_s)
    if state[:ticket].start_with?('hs503')
      io.write("HTTP/1.1 503 Service Unavailable\r\nRetry-After: 7\r\nContent-Length: 0\r\n\r\n")
      io.close
    elsif (match = state[:ticket].match(/\Ahs(401|403|404|409|408|429)/))
      io.write("HTTP/1.1 #{match[1]} Refused\r\nContent-Length: 0\r\n\r\n")
      io.close
    else
      driver.start
    end
  end

  def opened(driver, state)
    send_json(driver, state, type: 'hello', protocol: 'traderspost.stream.v1', session_id: 'ses_fake', heartbeat_interval_ms: 25_000,
                             expires_at: (Time.now + @expires_in).utc.iso8601(3), limits: {},
                             accounts: state[:ticket].start_with?('paper') ? [PAPER_ACCOUNT] : [],
                             sources: state[:ticket].start_with?('src') ? [{ id: 'massive', state: 'up' }, { id: 'traderspost', state: 'up' }] : [])
    record(:open, state[:ticket])
  end

  def messaged(driver, state, message)
    record(:recv, state[:ticket], message)
    ticket = state[:ticket]
    case message['op']
    when 'subscribe' then subscribed(driver, state, message, ticket)
    when 'unsubscribe' then send_json(driver, state, type: 'unsubscribed', id: message['id'], subscription_id: message['subscription_id'])
    when 'ping' then send_json(driver, state, type: 'pong', id: message['id']) unless ticket.start_with?('quiet')
    when 'reauthorize' then send_json(driver, state, type: 'reauthorized', id: message['id'], expires_at: (Time.now + @expires_in).utc.iso8601(3))
    end
  end

  def subscribed(driver, state, message, ticket)
    return if ticket.start_with?('quiet')
    return refuse(driver, state, message) if refused?(ticket, message)

    send_json(driver, state, type: 'subscribed', id: message['id'], subscription_id: 'sub1', channels: message['channels'],
                             accounts: ticket.start_with?('paper') ? [PAPER_ACCOUNT.fetch(:connection_account_id)] : [],
                             sources: Array(message['sources']))
    case ticket
    when /\Aonlymarket/ then close_with(driver, state, 4409) if message['channels'].include?('quotes')
    when /\Ac(\d{4})/ then close_with(driver, state, Regexp.last_match(1).to_i)
    when /\Azero/
      send_json(driver, state, type: 'goodbye', reason: 'going_away', reconnect_after_ms: 0)
      driver.close('restart', 4503)
    when /\Abye/
      send_json(driver, state, type: 'goodbye', reason: 'going_away', reconnect_after_ms: 300)
      driver.close('restart', 4503)
    when /\Areal/
      endpoint = message['channels'].include?('quotes') ? 'market' : 'trading'
      SHARED_FRAMES.select { |entry| entry['endpoint'] == endpoint }.each { |entry| state[:lock].synchronize { driver.text(JSON.generate(entry['frame'])) } }
    when /\Amany/ then 40.times { |i| send_json(driver, state, quote(i)) }
    else
      send_json(driver, state, quote(0, paper: ticket.start_with?('paper')))
      send_json(driver, state, type: 'future.thing', answer: 42)
    end
  end

  # `refuseall`: every subscribe; `refusetrading`: the orders and positions one; `refusem1`: the first quotes one.
  def refused?(ticket, message)
    ticket.start_with?('refuseall') ||
      (ticket.start_with?('refusetrading') && message['channels'] != ['quotes']) ||
      (ticket.start_with?('refusem1') && message['id'] == 'm1')
  end

  def refuse(driver, state, message)
    send_json(driver, state, type: 'error', id: message['id'], code: 'limit_exceeded', message: 'Too many symbols.')
    send_json(driver, state, quote(0)) if message['id'] != 'm1'
  end

  def close_with(driver, state, code)
    send_json(driver, state, type: 'goodbye', reason: 'replaced') if code == 4409
    driver.close('closing', code)
  end

  def quote(index, paper: false)
    source = paper ? PAPER_ACCOUNT.slice(:connection_account_id, :mode, :broker_slug, :platform_broker_slug) : { connection_account_id: 'acc', mode: 'paper', broker_slug: 'alpaca', platform_broker_slug: 'alpaca' }
    { type: 'quote', subscriptions: ['sub1'], source: source,
      data: { symbol: 'AAPL', asset_class: 'us_equity', bid: '189.10', ask: '189.12', last: "189.1#{index % 10}", mark: nil, quoted_at: nil, status: 'realtime', source: nil } }
  end

  def send_json(driver, state, hash)
    state[:lock].synchronize { driver.text(JSON.generate({ ts: Time.now.utc.iso8601 }.merge(hash))) }
  end
end

# Hands out a session for each call, with the ticket names given in order (the last repeats).
class FakeClient
  Session = Struct.new(:subprotocol, :endpoints, :accounts)
  Endpoints = Struct.new(:market, :trading)
  Endpoint = Struct.new(:url, :ticket, :expires_at)

  attr_reader :opened

  def initialize(gateway, tickets, error: nil, trading_endpoint: true)
    @gateway = gateway
    @trading_endpoint = trading_endpoint
    @tickets = tickets
    @error = error
    @opened = 0
    @mutex = Mutex.new
  end

  def streaming = self

  def open(**)
    raise @error if @error

    n = @mutex.synchronize { @opened += 1 }
    ticket = "#{@tickets[[n, @tickets.size].min - 1]}-#{n}"
    trading = @trading_endpoint ? Endpoint.new(@gateway.url('trading'), ticket, nil) : nil
    Session.new('traderspost.v1', Endpoints.new(Endpoint.new(@gateway.url('market'), ticket, nil), trading), @trading_endpoint ? nil : [])
  end
end

# Sessions whose addresses are the production ones, which the tests reach only through `gateway_url:`.
class RemoteClient < FakeClient
  def open(**)
    session = super
    session.endpoints.market.url = 'wss://api.invalid.example/stream/market'
    session.endpoints.trading.url = 'wss://api.invalid.example/stream/trading'
    session
  end
end

class FakeClock
  def initialize = (@now = 1000.0)
  def call = @now
  def advance(seconds) = (@now += seconds)
end

class StreamTest < Minitest::Test
  Stream = TradersPost::Stream

  def setup
    @gateway = FakeGateway.new
    @streams = []
    @threads_before = Thread.list.size
  end

  def teardown
    @streams.each(&:stop)
    @gateway.stop
  end

  def build(tickets, market: %w[AAPL], trading: nil, trading_endpoint: true, **options)
    client = FakeClient.new(@gateway, tickets, trading_endpoint: trading_endpoint)
    options = { poll_interval: 0.01, sleeper: ->(_) {}, jitter: -> { 0.5 } }.merge(options)
    stream = Stream.new(client, market: market, trading: trading, **options)
    @streams << stream
    [stream, client]
  end

  # Runs the stream, handing each event to the block; stops when the block returns :done (or after 10 seconds).
  def collect(stream)
    events = []
    Timeout.timeout(10) do
      stream.each do |event|
        events << event
        break if yield(event, events) == :done
      end
    end
    events
  end

  def wait_for(seconds = 5)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + seconds
    sleep 0.005 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    assert yield, 'timed out waiting for the gateway'
  end

  def test_the_handshake_offers_the_subprotocol_and_the_bearer_ticket_then_hello_subscribes_and_a_quote_is_typed
    stream, = build(%w[ok], market: { symbols: %w[AAPL], min_interval_ms: 250 })
    events = collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    handshake = @gateway.entries(:handshake).first
    assert_equal 'ok-1', handshake.ticket
    assert_includes handshake.value, 'traderspost.v1'
    assert_instance_of Stream::Hello, events.first
    assert_equal :market, events.first.endpoint
    subscribe = @gateway.received('subscribe').first.value
    assert_equal({ 'op' => 'subscribe', 'id' => 'm1', 'channels' => ['quotes'], 'symbols' => ['AAPL'], 'min_interval_ms' => 250 }, subscribe)
    quote = events.last
    assert_equal 'AAPL', quote.symbol
    assert_equal '189.10', quote.bid
    assert_equal '189.12', quote.ask
    assert_nil quote.mark
    assert_equal 'alpaca', quote.source['broker_slug']
    assert_equal 'AAPL', quote.raw['data']['symbol']
  end

  def test_an_unknown_message_type_is_surfaced_with_its_raw_json_and_the_stream_goes_on
    stream, = build(%w[ok])
    events = collect(stream) { |event| :done if event.is_a?(Stream::Unknown) }

    unknown = events.last
    assert_equal 'future.thing', unknown.type
    assert_equal({ 'type' => 'future.thing', 'answer' => 42 }, unknown.raw.reject { |key, _| key == 'ts' })
  end

  def test_the_parser_keeps_unknown_fields_and_survives_garbage
    assert_instance_of Stream::Unknown, Stream::Parser.parse(:market, 'not json')
    assert_instance_of Stream::Unknown, Stream::Parser.parse(:market, '[1,2]')
    pong = Stream::Parser.parse(:trading, '{"type":"pong","id":"p1","extra":true}')
    assert_equal 'p1', pong.id
    assert_equal true, pong.raw['extra']
    snapshot = Stream::Parser.parse(:trading, JSON.generate(type: 'snapshot', stream: 'positions', seq: 1, part: 1, parts: 2, data: [{ symbol: 'AAPL', quantity: '-3' }]))
    assert_equal [{ 'symbol' => 'AAPL', 'quantity' => '-3' }], snapshot.items
    assert_equal 2, snapshot.parts
    position = Stream::Parser.parse(:trading, JSON.generate(type: 'position', seq: 4, data: { symbol: 'ES', side: 'short', quantity: '-1', closed: false }))
    assert_equal '-1', position.quantity
    order = Stream::Parser.parse(:trading, JSON.generate(type: 'order', seq: 2, event: 'filled', data: { id: 'o1', symbol: 'AAPL' }, fill: { quantity: '1' }))
    assert_equal 'filled', order.event
    assert_equal({ 'quantity' => '1' }, order.fill)
  end

  def test_a_ping_goes_out_every_interval_and_the_pong_comes_back
    clock = FakeClock.new
    stream, = build(%w[ok], clock: clock)
    pong = nil
    collect(stream) do |event|
      clock.advance(21) if event.is_a?(Stream::Unknown)
      pong = event if event.is_a?(Stream::Pong)
      :done if pong
    end

    ping = @gateway.received('ping').first.value
    assert_match(/\Ap\d+\z/, ping['id'])
    assert_equal ping['id'], pong.id
  end

  def test_sixty_seconds_of_silence_drops_the_socket_and_reconnects_with_a_new_session
    clock = FakeClock.new
    stream, client = build(%w[quiet ok], clock: clock)
    notices = []
    collect(stream) do |event|
      clock.advance(61) if event.is_a?(Stream::Hello) && client.opened == 1
      notices << event if event.is_a?(Stream::Notice)
      :done if event.is_a?(Stream::Quote)
    end

    assert_equal %i[silent reconnecting], notices.map(&:kind)
    assert_equal %w[quiet-1 ok-2], @gateway.entries(:handshake).map(&:ticket)
    assert_equal 2, @gateway.received('subscribe').size, 'the second socket subscribes again'
  end

  def test_the_session_is_renewed_before_it_ends_with_the_ticket_of_a_new_session
    offset = 0
    client = nil
    opened = -> { client.opened }
    stream, built = build(%w[ok], wall_clock: -> { Time.now + (opened.call >= 2 ? 0 : offset) })
    client = built
    reauthorized = nil
    collect(stream) do |event|
      offset = 800 if event.is_a?(Stream::Unknown)
      reauthorized = event if event.is_a?(Stream::Reauthorized)
      :done if reauthorized
    end

    command = @gateway.received('reauthorize').first.value
    assert_equal 'ok-2', command['ticket']
    assert_equal 2, client.opened
    assert_equal 1, @gateway.entries(:handshake).size, 'the socket stayed up'
    refute_nil reauthorized.expires_at
  end

  def test_a_session_shorter_than_the_renew_lead_is_renewed_at_half_its_life_not_in_a_loop
    @gateway.stop
    @gateway = FakeGateway.new(expires_in: 100)
    offset = 0
    stream, client = build(%w[ok], wall_clock: -> { Time.now + offset }, ping_interval: 0.02)
    renewed = 0
    collect(stream) do |event|
      next unless event.is_a?(Stream::Unknown)

      seen = @gateway.received('ping').size
      wait_for { @gateway.received('ping').size >= seen + 5 }
      renewed = @gateway.received('reauthorize').size
      assert_equal 1, client.opened
      offset = 60 # past half of the 100 s the session lasts
      wait_for { @gateway.received('reauthorize').size == 1 }
      seen = @gateway.received('ping').size
      wait_for { @gateway.received('ping').size >= seen + 5 }
      :done
    end

    assert_equal 0, renewed, 'not renewed the moment it starts'
    assert_equal 1, @gateway.received('reauthorize').size
  end

  def test_access_removed_and_protocol_errors_raise_without_reconnecting
    { 4403 => 'c4403', 4400 => 'c4400' }.each do |code, ticket|
      stream, client = build([ticket])
      error = assert_raises(TradersPost::StreamClosedError) { collect(stream) { nil } }
      assert_equal code, error.close_code
      assert_equal :market, error.endpoint
      assert_equal 1, client.opened, "#{code} must not reconnect"
      refute_includes error.message, ticket
    end
  end

  def test_idle_ends_the_endpoint_without_reconnecting
    stream, client = build(['c4410'])
    events = collect(stream) { nil }

    closed = events.grep(Stream::Closed).first
    assert_equal 4410, closed.code
    assert_equal :stop, closed.action
    assert_equal 1, client.opened
  end

  def test_replaced_raises_after_the_events_before_it_without_reconnecting
    stream, client = build(['c4409'])
    events = []
    error = assert_raises(TradersPost::StreamReplacedError) { collect(stream) { |event| events << event && nil } }

    assert_kind_of TradersPost::StreamClosedError, error
    assert_equal 4409, error.close_code
    assert_equal :market, error.endpoint
    assert_equal :fatal, events.grep(Stream::Closed).first.action
    assert_equal 1, client.opened
    assert_predicate stream, :stopped?
  end

  def test_replaced_on_one_endpoint_ends_the_stream_for_both
    stream, = build(%w[onlymarket], trading: true)

    assert_raises(TradersPost::StreamReplacedError) { collect(stream) { nil } }
    assert_predicate stream, :stopped?
  end

  def test_replaced_reconnects_only_when_asked
    stream, client = build(%w[c4409 ok], reconnect_replaced: true)
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal 2, client.opened
  end

  def test_a_slow_consumer_close_reconnects_with_backoff_and_resubscribes
    waits = []
    stream, client = build(%w[c4509 ok], sleeper: ->(seconds) { waits << seconds })
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal 2, client.opened
    assert_equal [1.5], waits
    assert_equal 2, @gateway.received('subscribe').size
  end

  def test_goodbye_reconnect_after_ms_sets_the_wait_with_jitter_up_to_one_and_a_half_times
    waits = []
    stream, = build(%w[bye ok], sleeper: ->(seconds) { waits << seconds }, jitter: -> { 1.0 })
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_in_delta 1.0 + 1.0, waits.first, 0.0001, 'the back-off (1 s + jitter) is the floor, the 0.3 s asked only lengthens it'
  end

  def test_a_refused_handshake_waits_for_retry_after
    waits = []
    stream, client = build(%w[hs503 ok], sleeper: ->(seconds) { waits << seconds })
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal [7.0], waits
    assert_equal 2, client.opened
  end

  def test_no_reconnect_comes_sooner_than_a_second_even_after_a_goodbye_of_zero_or_a_clean_close
    %w[zero c1000].each do |kind|
      waits = []
      stream, = build([kind, 'ok'], sleeper: ->(seconds) { waits << seconds }, jitter: -> { 0.0 })
      collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

      assert_operator waits.first, :>=, 1.0, kind
    end
  end

  def test_an_immediate_close_after_connecting_backs_off_exponentially_with_jitter_and_never_spins
    waits = []
    stream, = build(%w[c1000 c1000 c1000 c1000 ok], sleeper: ->(seconds) { waits << seconds }, jitter: -> { 0.25 })
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal [1.25, 2.25, 4.25, 8.25], waits
  end

  def test_a_retry_after_of_zero_still_waits_the_minimum
    flaky = FakeClient.new(@gateway, %w[ok])
    calls = 0
    flaky.define_singleton_method(:open) do |**|
      calls += 1
      raise TradersPost::RateLimitError.new('slow', status: 429, retry_after: 0.0) if calls == 1

      super()
    end
    waits = []
    stream = Stream.new(flaky, market: %w[AAPL], poll_interval: 0.01, sleeper: ->(seconds) { waits << seconds }, jitter: -> { 0.0 })
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal [1.0], waits
  end

  def test_a_session_error_a_repeat_cannot_fix_stops_the_stream_without_a_second_request
    [[401, TradersPost::AuthenticationError], [403, TradersPost::PermissionError], [404, TradersPost::NotFoundError], [409, TradersPost::ConflictError]].each do |status, klass|
      client = FakeClient.new(@gateway, %w[ok], error: klass.new('no', status: status))
      waits = []
      stream = Stream.new(client, market: %w[AAPL], poll_interval: 0.01, sleeper: ->(seconds) { waits << seconds })

      assert_raises(klass) { collect(stream) { nil } }
      assert_empty waits, status.to_s
    end
  end

  def test_a_handshake_the_gateway_refuses_with_403_stops_the_stream_after_one_attempt
    waits = []
    stream, client = build(%w[hs403], sleeper: ->(seconds) { waits << seconds })
    error = assert_raises(TradersPost::PermissionError) { collect(stream) { nil } }

    assert_equal 403, error.status
    assert_empty waits
    assert_equal 1, client.opened
    assert_equal 1, @gateway.entries(:handshake).size
  end

  def test_a_handshake_refused_with_401_gets_one_fresh_session_and_a_second_refusal_ends_the_stream
    waits = []
    stream, client = build(%w[hs401 ok], sleeper: ->(seconds) { waits << seconds })
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal 2, client.opened
    assert_equal 1, waits.size

    stream, client = build(%w[hs401], sleeper: ->(seconds) { waits << seconds })
    error = assert_raises(TradersPost::AuthenticationError) { collect(stream) { nil } }

    assert_equal 401, error.status
    assert_equal 2, client.opened, 'one try, one retry, then it ends'
  end

  def test_the_401_allowance_comes_back_after_a_connection_that_reached_hello
    stream, client = build(%w[hs401 c4509 hs401 hs401], sleeper: ->(_) {})
    assert_raises(TradersPost::AuthenticationError) { collect(stream) { nil } }

    # 401 (retried), c4509 reached hello, 401 (retried again: the allowance came back), 401 (ends)
    assert_equal 4, client.opened
  end

  def test_a_handshake_refused_with_403_404_or_409_stops_at_once_and_408_or_429_waits
    [[403, TradersPost::PermissionError], [404, TradersPost::Error], [409, TradersPost::Error]].each do |status, klass|
      waits = []
      stream, client = build(["hs#{status}"], sleeper: ->(seconds) { waits << seconds })
      error = assert_raises(klass) { collect(stream) { nil } }

      assert_equal status, error.status
      assert_equal 1, client.opened
      assert_empty waits
    end
    [408, 429].each do |status|
      waits = []
      stream, client = build(["hs#{status}", 'ok'], sleeper: ->(seconds) { waits << seconds })
      collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

      assert_equal 2, client.opened, status.to_s
      assert_equal 1, waits.size
    end
  end

  def test_a_failed_renewal_waits_for_retry_after_and_backs_off_and_a_final_answer_ends_the_renewals
    [[TradersPost::ServerError.new('down', status: 503, retry_after: 100.0), true], [TradersPost::AuthenticationError.new('revoked', status: 401), false]].each do |error, retried|
      offset = 0
      stream, client = build(%w[ok], wall_clock: -> { Time.now + offset }, ping_interval: 0.02)
      original = client.method(:open)
      client.define_singleton_method(:open) { |**args| @opened.zero? ? original.call(**args) : (@opened += 1) && raise(error) }
      failed = 0
      collect(stream) do |event|
        offset = 800 if event.is_a?(Stream::Unknown)
        next unless event.is_a?(Stream::Notice) && event.kind == :renew_failed

        failed += 1
        seen = @gateway.received('ping').size
        offset = 860 # 60 s later: the old fixed 30 s wait would have tried again
        wait_for { @gateway.received('ping').size >= seen + 3 } # the socket thread went round its timers several times
        :done
      end

      assert_equal 1, failed
      assert_equal 2, client.opened, "#{error.class}: #{retried ? 'the next renewal waits for Retry-After' : 'a final answer is not asked again'}"
    end
  end

  def test_a_retry_after_is_waited_in_full_up_to_an_hour
    { 900.0 => 900.0, 7200.0 => 3600.0 }.each do |asked, waited|
      flaky = FakeClient.new(@gateway, %w[ok])
      calls = 0
      flaky.define_singleton_method(:open) do |**|
        calls += 1
        raise TradersPost::RateLimitError.new('slow', status: 429, retry_after: asked) if calls == 1

        super()
      end
      waits = []
      stream = Stream.new(flaky, market: %w[AAPL], poll_interval: 0.01, sleeper: ->(seconds) { waits << seconds }, jitter: -> { 0.0 })
      collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

      assert_equal [waited], waits, "Retry-After: #{asked}"
    end
  end

  def test_the_backoff_doubles_and_is_capped
    waits = []
    stream, = build(%w[c4509 c4509 c4509 c4509 c4509 c4509 ok], sleeper: ->(seconds) { waits << seconds })
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal [1.5, 2.5, 4.5, 8.5, 16.5, 30.5], waits
  end

  def real(type, event = nil, stream = nil)
    REAL_FRAMES.select { |frame| frame['type'] == type && (event.nil? || frame['event'] == event) && (stream.nil? || frame['stream'] == stream) }
  end

  # What a decoded event says, in the words of the shared expectations (the wire's names, the same list in every SDK).
  def facts_of(event)
    case event
    when Stream::Hello then { 'type' => 'hello', 'heartbeat_interval_ms' => event.heartbeat_interval_ms, 'accounts' => event.accounts.size }
    when Stream::Subscribed then { 'type' => 'subscribed', 'subscription_id' => event.subscription_id }
    when Stream::Snapshot
      { 'type' => 'snapshot', 'stream' => event.stream, 'seq' => event.seq, 'reason' => event.reason, 'part' => event.part, 'parts' => event.parts,
        'items' => event.items.size, 'symbol' => event.stream == 'orders' ? event.items.first.symbol : event.items.first['symbol'] }
    when Stream::OrderUpdate
      { 'type' => 'order', 'event' => event.event, 'seq' => event.seq, 'id' => event.order.id, 'status' => event.order.status, 'symbol' => event.order.symbol,
        'quantity' => event.order.quantity, 'filled_quantity' => event.order.filled_quantity, 'fill_price' => event.fill&.fetch('price') }
    when Stream::PositionUpdate
      { 'type' => 'position', 'seq' => event.seq, 'symbol' => event.symbol, 'side' => event.side, 'closed' => event.closed, 'quantity' => event.quantity,
        'average_entry_price' => event.average_entry_price }
    when Stream::Quote then { 'type' => 'quote', 'symbol' => event.symbol, 'bid' => event.bid, 'ask' => event.ask, 'broker_slug' => event.source['broker_slug'] }
    when Stream::AccountStatus then { 'type' => 'account.status', 'state' => event.state, 'channel' => event.channel }
    when Stream::ErrorMessage then { 'type' => 'error', 'code' => event.code, 'message' => event.message }
    else flunk "a real frame was read as #{event.class}"
    end
  end

  def test_every_real_frame_is_read_as_its_own_type_with_the_facts_every_sdk_asserts
    SHARED_FRAMES.each do |entry|
      event = Stream::Parser.parse(entry['endpoint'].to_sym, JSON.generate(entry['frame']))

      assert_equal entry['expect'], facts_of(event), entry['name']
    end
  end

  def test_the_frames_of_each_endpoint_reach_a_stream_as_their_own_types_in_order
    { 'market' => { market: %w[BTC-USD] }, 'trading' => { market: nil, trading: true } }.each do |endpoint, options|
      entries = SHARED_FRAMES.select { |entry| entry['endpoint'] == endpoint }
      stream, = build(%w[real], **options)
      events = collect(stream) { |_, all| :done if wire(all).size >= entries.size + 2 }

      # The gateway of the test says hello and answers the subscription first, as the real one does.
      assert_equal entries.map { |entry| entry['expect'] }, wire(events).drop(2).map { |event| facts_of(event) }, endpoint
    end
  end

  def wire(events) = events.reject { |event| event.is_a?(Stream::Notice) || event.is_a?(Stream::Closed) || event.is_a?(Stream::Unknown) }

  def test_every_kind_of_real_frame_decodes_into_its_struct
    parser = Stream::Parser
    events = REAL_FRAMES.map { |frame| parser.parse(:trading, JSON.generate(frame)) }

    refute(events.any? { |event| event.is_a?(Stream::Unknown) }, 'a real frame was not recognised')
    assert_equal REAL_FRAMES.map { |frame| frame['type'] }, events.map { |event| event.raw['type'] }

    orders = events.grep(Stream::OrderUpdate)
    assert_equal %w[canceled created filled replaced updated], orders.map(&:event).uniq.sort
    orders.each do |update|
      assert_instance_of TradersPost::Order, update.order, "the #{update.event} order was not decoded: #{update.raw['data']}"
      assert_equal update.raw['data']['id'], update.order.id
      assert_equal update.raw['data']['status'], update.order.status
      assert_equal update.raw['data']['quantity'], update.order.quantity
      assert_equal update.raw['data']['filled_quantity'], update.order.filled_quantity
      assert_equal update.raw['data']['limit_price'].to_s, update.order.limit_price.to_s
      assert_instance_of String, update.order.quantity
      assert_equal 'orders', update.raw['stream']
      assert_instance_of Integer, update.seq
      assert_equal 'alpaca', update.broker_slug
    end
    filled = orders.find { |update| update.event == 'filled' }
    assert_equal filled.raw['fill'], filled.fill
    assert_equal 'filled', filled.order.status

    positions = events.grep(Stream::PositionUpdate)
    refute_empty positions
    positions.each do |change|
      assert_equal change.raw['data']['symbol'], change.symbol
      assert_equal change.raw['data']['quantity'], change.quantity
      assert_equal change.raw['data']['closed'], change.closed
      assert_equal change.raw['data']['side'], change.side
      assert(change.raw['data']['average_entry_price'] == change.average_entry_price)
    end
    assert(positions.any? { |change| change.average_entry_price.nil? }, 'the real position change has a null average_entry_price')

    snapshots = events.grep(Stream::Snapshot)
    orders_snapshot = snapshots.find { |snapshot| snapshot.stream == 'orders' }
    positions_snapshot = snapshots.find { |snapshot| snapshot.stream == 'positions' }
    assert_equal orders_snapshot.raw['data'].size, orders_snapshot.items.size
    orders_snapshot.items.each { |item| assert_instance_of TradersPost::Order, item }
    assert_equal positions_snapshot.raw['data'], positions_snapshot.items
    assert_equal 'subscribe', orders_snapshot.reason

    quote = events.grep(Stream::Quote).first
    assert_equal real('quote').first['data']['symbol'], quote.symbol
    assert_instance_of String, quote.bid
    assert_equal :trading, quote.endpoint
  end

  def test_real_frames_replayed_by_the_gateway_reach_the_consumer_typed
    market, = build(%w[real], market: %w[BTC-USD])
    quotes = collect(market) { |_, all| :done if all.grep(Stream::Quote).size >= real('quote').size }.grep(Stream::Quote)
    assert_equal real('quote').map { |frame| frame['data']['last'] }, quotes.map(&:last)

    trading, = build(%w[real], market: nil, trading: true)
    events = collect(trading) { |_, all| :done if all.grep(Stream::OrderUpdate).size >= real('order').size && all.grep(Stream::PositionUpdate).size >= real('position').size }

    assert_equal real('order').map { |frame| frame['event'] }, events.grep(Stream::OrderUpdate).map(&:event)
    assert(events.grep(Stream::OrderUpdate).all? { |update| update.order.is_a?(TradersPost::Order) })
    assert_equal real('position').map { |frame| frame['data']['quantity'] }, events.grep(Stream::PositionUpdate).map(&:quantity)
    assert_equal 2, events.grep(Stream::Snapshot).size
    assert_empty events.grep(Stream::Unknown)
  end

  def test_a_gateway_url_replaces_scheme_host_and_port_of_the_session_address_and_keeps_its_path
    client = RemoteClient.new(@gateway, %w[ok])
    stream = Stream.new(client, market: %w[AAPL], poll_interval: 0.01, sleeper: ->(_) {}, gateway_url: "http://127.0.0.1:#{@gateway.port}")
    @streams << stream
    events = collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_instance_of Stream::Quote, events.last
    assert_equal 'ok-1', @gateway.entries(:handshake).first.ticket
  end

  def test_a_gateway_url_with_a_path_keeps_it_as_a_prefix_of_the_stream_path_without_a_double_slash
    ['', '/', '/prefix', '/prefix/', '/a/b'].each do |path|
      gateway = FakeGateway.new
      client = RemoteClient.new(gateway, %w[ok])
      stream = Stream.new(client, market: %w[AAPL], trading: true, poll_interval: 0.01, sleeper: ->(_) {}, gateway_url: "http://127.0.0.1:#{gateway.port}#{path}")
      collect(stream) { |_, events| :done if events.grep(Stream::Quote).size >= 2 }
      prefix = path.sub(%r{/+\z}, '')

      assert_equal ["#{prefix}/stream/market", "#{prefix}/stream/trading"], gateway.entries(:path).map(&:value).sort, path
    ensure
      stream&.stop
      gateway&.stop
    end
  end

  def test_the_client_option_is_used_by_client_stream_and_a_stream_option_overrides_it
    client = TradersPost::Client.new('t', http_client: ->(_) {}, gateway_url: 'wss://client.internal:8443')
    seen = []
    factory = ->(uri, **) { seen << uri.to_s && raise(IOError, 'stop here') }
    stream = nil
    [{}, { gateway_url: 'ws://stream.internal' }].each do |options|
      stream = client.stream(market: %w[AAPL], poll_interval: 0.01, max_attempts: 0, socket_factory: factory, **options)
      stream.define_singleton_method(:session_for) do |_name|
        Struct.new(:subprotocol, :endpoints).new('traderspost.v1', Struct.new(:market, :trading).new(Struct.new(:url, :ticket, :expires_at).new('wss://api.example/stream/market?x=1', 't', nil), nil))
      end
      assert_raises(TradersPost::ConnectionError) { stream.each { nil } }
    end

    assert_equal ['wss://client.internal:8443/stream/market?x=1', 'ws://stream.internal/stream/market?x=1'], seen
  end

  def test_the_gateway_url_is_validated_and_normalised
    ok = { 'wss://relay.internal:8443' => 'wss://relay.internal:8443', 'ws://127.0.0.1:9' => 'ws://127.0.0.1:9', 'http://localhost:3000' => 'ws://localhost:3000',
           'https://relay.internal' => 'wss://relay.internal', 'HTTPS://Relay.internal:443/' => 'wss://Relay.internal', ' wss://[::1]:8443 ' => 'wss://[::1]:8443',
           'wss://proxy.example/tp' => 'wss://proxy.example/tp', 'https://proxy.example/tp/' => 'wss://proxy.example/tp', 'ws://h:9/a/b//' => 'ws://h:9/a/b' }
    ok.each { |given, base| assert_equal base, Stream.gateway_base(given), given }
    ['wss://relay.internal/stream?x=1', 'wss://relay.internal?x=1', 'wss://relay.internal#f', 'wss://user:pw@relay.internal', 'ftp://relay.internal', 'relay.internal:8443',
     'wss://', 'wss://relay.internal:abc', 'not a url'].each do |bad|
      error = assert_raises(TradersPost::ConfigurationError, bad) { Stream.gateway_base(bad) }
      assert_includes error.message, 'is not a ws, wss, http or https address with a host and no query, fragment or credentials'
    end
  end

  def test_the_gateway_url_is_never_read_from_the_environment
    previous = ENV.fetch('TRADERSPOST_GATEWAY_URL', nil)
    ENV['TRADERSPOST_GATEWAY_URL'] = 'https://env.internal:9443'

    assert_nil Stream.gateway_base(nil)
    assert_nil Stream.gateway_base('')
    assert_nil TradersPost::Client.new('t').stream(market: %w[AAPL]).gateway_url
    assert_equal 'ws://option.internal', TradersPost::Client.new('t', gateway_url: 'ws://option.internal').stream(market: %w[AAPL]).gateway_url
    ENV['TRADERSPOST_GATEWAY_URL'] = 'wss://relay.internal?bad'
    TradersPost::Client.new('t') # an invalid value in the environment is not even looked at
  ensure
    previous.nil? ? ENV.delete('TRADERSPOST_GATEWAY_URL') : ENV['TRADERSPOST_GATEWAY_URL'] = previous
  end

  def test_an_invalid_gateway_url_raises_when_the_client_or_the_stream_is_built
    assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new('t', gateway_url: 'wss://relay.internal/x?y=1') }
    client = TradersPost::Client.new('t')
    assert_raises(TradersPost::ConfigurationError) { client.stream(market: %w[AAPL], gateway_url: 'ftp://relay.internal') }
  end

  def test_reconnect_notices_are_numbered_from_one_and_start_again_after_a_stable_connection
    stream, = build(%w[c4509], jitter: -> { 0.0 })
    events = collect(stream) { |_, all| :done if all.grep(Stream::Notice).count { |n| n.kind == :reconnecting } >= 3 }
    reconnects = events.grep(Stream::Notice).select { |notice| notice.kind == :reconnecting }

    assert_equal [1, 2, 3], reconnects.first(3).map(&:attempt)
    assert_equal [1.0, 2.0, 4.0], reconnects.first(3).map(&:wait)
  end

  def test_stop_from_another_thread_wakes_a_backoff_at_once
    stream, = build(%w[c4509], sleeper: nil, jitter: -> { 0.0 })
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Thread.new do
      wait_for { @gateway.entries(:closed).size >= 1 }
      sleep 0.2
      stream.stop
    end
    events = collect(stream) { nil }
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 1.5, 'the 1 second back-off was not interrupted'
    assert_equal :reconnecting, events.grep(Stream::Notice).last.kind
    assert stream.stopped?
  end

  def test_stop_is_idempotent_and_leaves_no_threads
    stream, = build(%w[ok])
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }
    stream.stop
    stream.stop

    wait_for { Thread.list.size <= @threads_before + 2 } # the gateway's own connection threads end with the sockets
    assert_empty(Thread.list.select { |t| t.alive? && t.backtrace&.any? { |l| l.include?('stream.rb') } })
  end

  def test_a_stream_is_used_once
    stream, = build(%w[ok])
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_raises(TradersPost::InvalidArgumentError) { stream.each { nil } }
  end

  def test_each_without_a_block_is_an_enumerator
    stream, = build(%w[ok])
    first = stream.each.first(2)

    assert_instance_of Stream::Hello, first[0]
    assert_equal 2, first.size
  end

  def test_drop_oldest_keeps_the_buffer_bounded_and_counts_what_it_dropped
    stream, = build(%w[many], buffer: 2, overflow: :drop_oldest)
    stream.send(:start)
    wait_for { @gateway.entries(:recv).size >= 1 }
    wait_for { stream.dropped.positive? }
    stream.stop

    assert_operator stream.dropped, :>, 0
  end

  def test_a_full_blocking_queue_holds_the_producer_until_the_consumer_reads
    queue = Stream::EventQueue.new(1, :block)
    assert queue.push(:a)
    pushed = Queue.new
    producer = Thread.new { pushed << queue.push(:b) }
    sleep 0.05
    assert_empty pushed
    assert_equal :a, queue.pop
    assert_equal true, pushed.pop
    queue.close(drain: false)
    assert_nil queue.pop
    refute queue.push(:c)
    producer.join
  end

  def test_a_consumer_slower_than_the_silence_limit_does_not_make_a_live_socket_look_silent
    clock = FakeClock.new
    stream, client = build(%w[ok], clock: clock, buffer: 1)
    queue = stream.instance_variable_get(:@queue)
    notices = []
    advanced = false
    collect(stream) do |event|
      notices << event if event.is_a?(Stream::Notice)
      if event.is_a?(Stream::Hello) && !advanced
        advanced = true
        # The reader waits on the full buffer (the answer to the subscription is in it) while the consumer takes its time.
        wait_for { queue.instance_variable_get(:@items).size == 1 }
        sleep 0.05
        clock.advance(100)
      end
      :done if event.is_a?(Stream::Pong) || event.is_a?(Stream::Notice)
    end

    assert_empty notices.map(&:kind)
    assert_equal 1, client.opened
  end

  def test_a_paper_only_session_lists_the_paper_account_and_streams_its_quotes_without_a_trading_endpoint
    stream, client = build(%w[paper], market: { symbols: %w[AAPL], accounts: 'all' }, trading_endpoint: false)
    events = collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal 1, client.opened
    assert_equal [:market], events.map(&:endpoint).uniq
    account = events.grep(Stream::Hello).first.accounts.first
    assert_equal 'paper-1', account['connection_account_id']
    assert_equal ['quotes'], account['channels']
    assert_equal 'traderspost', account['broker_slug']
    assert_equal({ 'op' => 'subscribe', 'id' => 'm1', 'channels' => ['quotes'], 'symbols' => ['AAPL'], 'accounts' => 'all' }, @gateway.received('subscribe').first.value)
    assert_equal 'AAPL', events.last.symbol
    assert_equal 'paper-1', events.last.source['connection_account_id']
    assert_equal 'traderspost', events.last.source['broker_slug']
  end

  def test_a_session_with_no_connections_has_no_accounts_and_still_streams_quotes
    stream, client = build(%w[ok], market: %w[AAPL], trading_endpoint: false)
    events = collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal 1, client.opened
    assert_equal [], events.grep(Stream::Hello).first.accounts
    assert_equal 'AAPL', events.last.symbol
  end

  def test_a_sources_subscription_names_only_the_sources_and_the_hello_lists_them
    stream, = build(%w[src], market: { sources: %w[massive] }, trading_endpoint: false)
    events = collect(stream) { |event| :done if event.is_a?(Stream::Subscribed) }

    assert_equal %w[massive traderspost], events.grep(Stream::Hello).first.sources.map { |source| source['id'] }
    assert_equal({ 'op' => 'subscribe', 'id' => 'm1', 'channels' => ['quotes'], 'sources' => ['massive'] }, @gateway.received('subscribe').first.value)
    assert_equal %w[massive], events.last.sources
    assert_equal [], events.last.accounts
  end

  def test_a_sources_subscription_can_be_added_to_a_running_stream
    stream, = build(%w[src], market: %w[AAPL], trading_endpoint: false)
    collect(stream) do |event|
      if event.is_a?(Stream::Hello)
        stream.subscribe(:market, sources: %w[traderspost])
        :done
      end
    end
    wait_for { @gateway.received('subscribe').size >= 2 }

    assert_equal %w[traderspost], @gateway.received('subscribe').last.value['sources']
  end

  def test_asking_for_orders_when_the_session_has_no_trading_endpoint_raises_a_clear_error
    stream, = build(%w[ok], market: nil, trading: true, trading_endpoint: false)
    error = assert_raises(TradersPost::ConfigurationError) { Timeout.timeout(10) { stream.each { nil } } }

    assert_includes error.message, 'no trading endpoint'
    assert_includes error.message, 'stream:trading'
    assert_includes error.message, 'orders.list'
    refute_includes error.message, 'cannot stream'
    refute_includes error.message, 'accounts is empty'
    assert_empty @gateway.received('subscribe')
  end

  def test_asking_for_quotes_and_orders_when_the_session_has_no_trading_endpoint_ends_the_stream_with_the_error
    stream, = build(%w[ok], market: %w[AAPL], trading: true, trading_endpoint: false)
    error = assert_raises(TradersPost::ConfigurationError) { Timeout.timeout(10) { stream.each { nil } } }

    assert_includes error.message, 'no trading endpoint'
  end

  def test_both_endpoints_run_side_by_side
    stream, client = build(%w[ok], market: %w[AAPL], trading: true)
    endpoints = collect(stream) { |_, events| :done if events.grep(Stream::Hello).map(&:endpoint).uniq.size == 2 }.grep(Stream::Hello).map(&:endpoint)

    assert_equal %i[market trading], endpoints.uniq.sort
    assert_equal 1, client.opened, 'both endpoints connect with the one session'
    channels = @gateway.received('subscribe').map { |e| e.value['channels'] }
    wait_for { @gateway.received('subscribe').size >= 2 }
    assert_includes channels + @gateway.received('subscribe').map { |e| e.value['channels'] }, %w[orders positions]
  end

  def test_a_refused_subscription_with_no_other_one_ends_the_stream_after_its_message
    stream, client = build(%w[refuseall])
    events = []
    error = assert_raises(TradersPost::StreamSubscriptionRefusedError) { collect(stream) { |event| events << event && nil } }

    assert_kind_of TradersPost::StreamClosedError, error
    assert_equal 'm1', error.subscription_id
    assert_equal :market, error.endpoint
    assert_nil error.close_code
    assert_includes error.message, 'm1'
    assert_includes error.message, 'limit_exceeded'
    assert_kind_of Stream::ErrorMessage, events.grep_v(Stream::Notice).last
    assert_equal 1, client.opened, 'no reconnect'
  end

  def test_a_refused_subscription_beside_a_live_one_is_only_a_message
    stream, = build(%w[refusem1])
    stream.subscribe(:market, %w[MSFT])
    events = collect(stream) { |event| :done if event.is_a?(Stream::Subscribed) }

    assert_equal ['m1'], events.grep(Stream::ErrorMessage).map(&:id)
  end

  def test_a_refusal_on_one_endpoint_leaves_the_stream_to_the_other
    stream, = build(%w[refusetrading], market: %w[AAPL], trading: true)
    seen = {}
    collect(stream) do |event|
      seen[event.class] = true
      :done if seen[Stream::ErrorMessage] && seen[Stream::Quote]
    end

    assert seen[Stream::ErrorMessage]
  end

  def test_a_token_provider_is_asked_for_every_session_and_its_failure_on_a_reconnect_is_retried
    calls = 0
    tokens = []
    http = lambda do |request|
      tokens << request.options[:headers]['Authorization']
      session = { subprotocol: 'traderspost.v1', endpoints: { market: { url: @gateway.url('market'), ticket: "#{tokens.size == 1 ? 'c4503' : 'ok'}-#{tokens.size}", expires_at: '2030-01-01T00:00:00Z' } },
                  accounts: [], limits: { max_connections: 2, max_subscriptions: 25, max_symbols: 100, max_message_bytes: 16_384 } }
      Typhoeus::Response.new(mock: true, code: 201, body: JSON.generate(session), headers: { 'Content-Type' => 'application/json' })
    end
    provider = lambda do
      calls += 1
      raise 'the refresh failed' if calls == 2

      "access-#{calls}"
    end
    client = TradersPost::Client.new(token_provider: provider, http_client: http)
    stream = client.stream(market: %w[AAPL], poll_interval: 0.01, sleeper: ->(_) {})
    @streams << stream
    events = collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    assert_equal ['Bearer access-1', 'Bearer access-3'], tokens
    assert(events.grep(Stream::Notice).any? { |notice| notice.kind == :session_failed })
    failed = events.grep(Stream::Notice).select { |notice| %i[session_failed reconnecting].include?(notice.kind) && notice.error.is_a?(TradersPost::TokenProviderError) }
    assert_equal %i[session_failed reconnecting], failed.map(&:kind)
    assert_equal 'the refresh failed', failed.last.error.cause.message
  end

  def test_a_token_provider_that_fails_on_the_first_connection_ends_the_stream
    client = TradersPost::Client.new(token_provider: -> { raise 'signed out' })
    stream = client.stream(market: %w[AAPL], poll_interval: 0.01, sleeper: ->(_) {})
    @streams << stream

    error = assert_raises(TradersPost::TokenProviderError) { collect(stream) { nil } }
    assert_equal 'signed out', error.cause.message
  end

  def test_a_token_provider_that_fails_after_a_failed_session_ends_a_stream_that_never_connected
    calls = 0
    http = lambda do |_request|
      Typhoeus::Response.new(mock: true, code: 503, body: '{"code":"unavailable"}', headers: { 'Content-Type' => 'application/problem+json' })
    end
    provider = lambda do
      calls += 1
      raise 'signed out' if calls > 1

      'access'
    end
    client = TradersPost::Client.new(token_provider: provider, http_client: http)
    stream = client.stream(market: %w[AAPL], poll_interval: 0.01, sleeper: ->(_) {})
    @streams << stream

    error = assert_raises(TradersPost::TokenProviderError) { collect(stream) { nil } }
    assert_equal 'signed out', error.cause.message
    assert_equal 2, calls
  end

  def test_a_refused_session_raises_the_api_error_and_keeps_the_ticket_out_of_it
    client = FakeClient.new(@gateway, %w[ok], error: TradersPost::ValidationError.new('streaming is not available', status: 422, code: 'streaming_not_available'))
    stream = Stream.new(client, market: %w[AAPL], poll_interval: 0.01)
    error = assert_raises(TradersPost::ValidationError) { collect(stream) { nil } }

    assert_equal 'streaming_not_available', error.code
  end

  def test_a_session_that_fails_for_a_while_is_retried_with_a_notice
    attempts = 0
    flaky = FakeClient.new(@gateway, %w[ok])
    flaky.define_singleton_method(:open) do |**|
      attempts += 1
      raise TradersPost::ServerError.new('boom', status: 503, retry_after: 4) if attempts == 1

      super()
    end
    waits = []
    stream = Stream.new(flaky, market: %w[AAPL], poll_interval: 0.01, sleeper: ->(seconds) { waits << seconds })
    events = collect(stream) { |event| :done if event.is_a?(Stream::Quote) }

    notice = events.grep(Stream::Notice).first
    assert_equal :session_failed, notice.kind
    assert_equal 'A new session could not be opened: boom.', notice.message
    assert_equal [4.0], waits
  end

  def test_the_client_builds_a_stream_with_the_ca_file_and_options
    client = TradersPost::Client.new('tp_pat_secret', base_url: 'http://127.0.0.1:1', ca_file: __FILE__)
    stream = client.stream(market: %w[AAPL])

    assert_equal __FILE__, stream.ca_file
    refute_includes stream.inspect, 'tp_pat_secret'
    assert_raises(TradersPost::InvalidArgumentError) { client.stream }
    assert_raises(TradersPost::InvalidArgumentError) { client.stream(market: []) }
    assert_raises(TradersPost::InvalidArgumentError) { client.stream(market: %w[AAPL], overflow: :bogus) }
  end

  def test_wss_verifies_the_certificate_and_trusts_a_given_ca_file
    key = OpenSSL::PKey::RSA.new(2048)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = 1
    cert.subject = cert.issuer = OpenSSL::X509::Name.parse('/CN=localhost')
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    extensions = OpenSSL::X509::ExtensionFactory.new(cert, cert)
    cert.add_extension(extensions.create_extension('subjectAltName', 'DNS:localhost,IP:127.0.0.1'))
    cert.sign(key, OpenSSL::Digest.new('SHA256'))
    ca_file = File.join(Dir.tmpdir, "stream-test-ca-#{Process.pid}.pem")
    File.write(ca_file, cert.to_pem)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key = key
    server = OpenSSL::SSL::SSLServer.new(TCPServer.new('127.0.0.1', 0), context)
    acceptor = Thread.new do
      loop { server.accept.close rescue nil } # rubocop:disable Style/RescueModifier
    end
    uri = URI("wss://localhost:#{server.addr[1]}/stream/market")

    assert_raises(OpenSSL::SSL::SSLError) { Stream.open_socket(uri, connect_timeout: 5) }
    Stream.open_socket(uri, ca_file: ca_file, connect_timeout: 5).close
  ensure
    acceptor&.kill
    server&.close
    FileUtils.rm_f(ca_file) if ca_file
  end

  def test_a_subscription_added_while_running_is_sent_on_the_live_socket
    stream, = build(%w[ok])
    id = nil
    collect(stream) do |event|
      id = stream.subscribe(:market, symbols: %w[TSLA], min_interval_ms: 100) if event.is_a?(Stream::Quote) && id.nil?
      :done if id && @gateway.received('subscribe').size >= 2
    end

    assert_equal 'm2', id
    second = @gateway.received('subscribe').last
    assert_equal 'ok-1', second.ticket
    assert_equal({ 'op' => 'subscribe', 'id' => 'm2', 'channels' => ['quotes'], 'symbols' => ['TSLA'], 'min_interval_ms' => 100 }, second.value)
  end

  def test_subscriptions_are_replayed_after_a_reconnect_and_an_ended_one_is_not
    stream, = build(%w[bye ok], market: %w[AAPL], trading: nil)
    added = nil
    hellos = 0
    collect(stream) do |event|
      if event.is_a?(Stream::Subscribed) && added.nil?
        added = stream.subscribe(:market, %w[TSLA])
        stream.unsubscribe('m1')
      end
      hellos += 1 if event.is_a?(Stream::Hello)
      :done if hellos == 2 && wait_for { @gateway.received('subscribe').any? { |e| e.ticket == 'ok-2' } }
    end

    replayed = @gateway.received('subscribe').select { |e| e.ticket == 'ok-2' }.map { |e| [e.value['id'], e.value['symbols']] }
    assert_equal [['m2', ['TSLA']]], replayed
  end

  def test_unsubscribe_sends_the_server_subscription_id
    stream, = build(%w[ok])
    collect(stream) do |event|
      stream.unsubscribe('m1') if event.is_a?(Stream::Subscribed)
      :done if event.is_a?(Stream::Unsubscribed)
    end

    command = @gateway.received('unsubscribe').first.value
    assert_equal 'sub1', command['subscription_id']
    assert_equal false, stream.unsubscribe('nope')
  end

  def test_subscribe_needs_an_endpoint_the_stream_has
    stream, = build(%w[ok])

    assert_raises(TradersPost::InvalidArgumentError) { stream.subscribe(:trading, true) }
    assert_raises(TradersPost::InvalidArgumentError) { stream.subscribe(:market, []) }
    assert_equal 'm2', stream.subscribe(:market, %w[MSFT])
  end

  def test_the_socket_goes_through_an_http_connect_proxy
    seen = Queue.new
    proxy = TCPServer.new('127.0.0.1', 0)
    Thread.new do
      loop do
        client = proxy.accept
        Thread.new(client) do |down|
          head = +''
          head << down.readpartial(1) until head.end_with?("\r\n\r\n")
          seen << head
          up = TCPSocket.new('127.0.0.1', @gateway.port)
          down.write("HTTP/1.1 200 Connection established\r\n\r\n")
          pipe = Thread.new { IO.copy_stream(up, down) rescue nil } # rubocop:disable Style/RescueModifier
          IO.copy_stream(down, up) rescue nil # rubocop:disable Style/RescueModifier
          pipe.kill
        end
      end
    rescue IOError
      nil
    end
    stream, = build(%w[ok], proxy: "http://me:s%40cret@127.0.0.1:#{proxy.addr[1]}")
    collect(stream) { |event| :done if event.is_a?(Stream::Quote) }
    request = seen.pop

    assert_includes request, "CONNECT 127.0.0.1:#{@gateway.port} HTTP/1.1"
    assert_includes request, "Proxy-Authorization: Basic #{['me:s@cret'].pack('m0')}"
  ensure
    proxy&.close
  end

  def test_a_proxy_that_refuses_the_tunnel_is_a_connect_failure
    proxy = TCPServer.new('127.0.0.1', 0)
    Thread.new do
      loop do
        client = proxy.accept
        client.readpartial(1024)
        client.write("HTTP/1.1 407 Proxy Authentication Required\r\n\r\n")
        client.close
      end
    rescue IOError
      nil
    end
    stream, = build(%w[ok], proxy: "http://127.0.0.1:#{proxy.addr[1]}")
    events = collect(stream) { |event| :done if event.is_a?(Stream::Notice) }

    assert_equal :connect_failed, events.last.kind
    assert_includes events.last.message, 'HTTP 407'
    assert_match(/\ACould not connect to the \w+ stream: .*\.\z/, events.last.message)
  ensure
    proxy&.close
  end

  def test_a_missing_websocket_driver_gives_an_install_hint
    code = <<~RUBY
      $LOAD_PATH.unshift('lib')
      require 'traderspost/errors'
      require 'traderspost/stream'
      begin
        TradersPost::Stream.load_driver!
      rescue TradersPost::StreamDependencyError => e
        puts e.message
      end
    RUBY
    out = IO.popen({ 'GEM_PATH' => '/nonexistent', 'GEM_HOME' => '/nonexistent', 'RUBYOPT' => nil }, ['ruby', '-W0', '-e', code], err: %i[child out], &:read)

    assert_includes out, "gem 'websocket-driver', '~> 0.7'"
    assert_includes out, 'Gemfile'
    assert_includes out, 'gem install websocket-driver'
  end
end
