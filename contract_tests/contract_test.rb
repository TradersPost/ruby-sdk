# frozen_string_literal: true

# Contract tests: the client against the shared mock of the API (contract/server.js).
# Set CONTRACT_BASE_URL (CI sets http://127.0.0.1:8089); without it the tests that need the mock are skipped.
# Run: ruby -I lib -I contract_tests contract_tests/contract_test.rb
require 'bigdecimal'
require 'erb'
require 'json'
require 'minitest/autorun'
require 'net/http'
require 'openssl'
require 'socket'
require 'zlib'
require 'stringio'
require 'tempfile'
require 'timeout'
require 'uri'
require 'traderspost'

class ContractTest < Minitest::Test
  BASE_URL = ENV.fetch('CONTRACT_BASE_URL', '').sub(%r{/+\z}, '')
  TOKEN = 'contract-test-token'
  ID = '8f0c2b6e-4a1d-4f7e-9c35-2d1e7a9b0c11'

  def setup
    mock('/__reset') unless BASE_URL.empty?
  end

  def teardown
    Typhoeus::Expectation.clear
  end

  def test_account_get_sends_the_bearer_token_and_parses_the_account
    account = client(TOKEN).account.get

    assert_instance_of TradersPost::AccountDetails, account
    assert_equal '9a4c2e17-3d58-4b60-a1f9-7c0e5d8b3a26', account.id
    assert_equal 'Wage Capital', account.name
    assert_equal true, account.is_active
    assert_equal 'America/New_York', account.timezone
    seen = mock('/__requests')
    assert_equal(['GET /v1/account'], seen.map { |r| "#{r['method']} #{r['path']}" })
    assert_equal "Bearer #{TOKEN}", seen.first['headers']['authorization']
    assert seen.first['headers']['user-agent'].start_with?('traderspost-ruby/'), "unexpected user agent: #{seen.first['headers']['user-agent']}"
    assert_nil seen.first['headers']['idempotency-key'], 'a read carries no Idempotency-Key'
  end

  def test_a_user_agent_suffix_is_appended
    TradersPost::Client.new(TOKEN, base_url: BASE_URL, user_agent: 'my-app/2.0').account.get

    assert_match(%r{\Atraderspost-ruby/\S+ my-app/2\.0\z}, mock('/__requests').first['headers']['user-agent'])
  end

  def test_list_all_walks_every_page_through_the_cursor
    names = client(TOKEN).strategies.list_all(limit: 1).map(&:name)

    assert_equal ['Momentum', 'Mean reversion'], names
    seen = mock('/__requests')
    assert_equal 2, seen.length
    assert_equal '1', seen[0]['query']['limit']
    assert_nil seen[0]['query']['cursor']
    assert_equal 'page2', seen[1]['query']['cursor']
  end

  def test_enumerating_list_all_again_starts_from_the_first_page
    walk = client(TOKEN).strategies.list_all(limit: 1)

    assert_equal walk.map(&:name), walk.map(&:name)
    assert_equal([nil, 'page2', nil, 'page2'], mock('/__requests').map { |request| request['query']['cursor'] })
  end

  def test_list_all_stops_early_when_only_the_first_items_are_asked_for
    first = client(TOKEN).strategies.list_all(limit: 1).first(1)

    assert_equal ['Momentum'], first.map(&:name)
    assert_equal 1, mock('/__requests').length
  end

  def test_enable_answers_the_written_result_and_sends_the_given_idempotency_key
    enabled = client(TOKEN).strategies.enable(ID, idempotency_key: 'key-123')

    assert_instance_of TradersPost::ToggleResult, enabled
    assert_equal true, enabled.enabled
    assert_equal true, enabled.changed
    seen = mock('/__requests')
    assert_equal(["POST /v1/strategies/#{ID}/enable"], seen.map { |r| "#{r['method']} #{r['path']}" })
    assert_equal 'key-123', seen.first['headers']['idempotency-key']
    assert_empty seen.first['query']
  end

  def test_a_write_without_a_key_gets_a_fresh_one_for_each_call
    strategies = client(TOKEN).strategies
    strategies.enable(ID)
    strategies.enable(ID)

    keys = mock('/__requests').map { |r| r['headers']['idempotency-key'] }
    assert(keys.all? { |key| key =~ /\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/ })
    assert_equal 2, keys.uniq.length
  end

  def test_a_write_answered_idempotency_in_progress_has_an_unknown_outcome_and_names_its_key
    strategies = client(TOKEN).strategies

    %w[a409 b409].each do |suffix|
      id = "00000000-0000-0000-0000-00000000#{suffix}"
      error = assert_raises(TradersPost::ConflictError) { strategies.enable(id, idempotency_key: 'key-123') }

      assert_equal 'idempotency_in_progress', error.code, suffix
      assert_equal true, error.outcome_unknown?, suffix
      assert_equal false, error.retryable?, suffix
      assert_equal 'key-123', error.idempotency_key, suffix
    end

    pending = '00000000-0000-0000-0000-00000000a409'
    [
      -> { strategies.preview_enable(pending) },
      -> { strategies.get(pending) },
      -> { strategies.enable('00000000-0000-0000-0000-000000000409') }
    ].each do |call|
      assert_equal false, assert_raises(TradersPost::ConflictError, &call).outcome_unknown?
    end
  end

  def test_preview_enable_answers_the_preview_and_sends_dry_run
    preview = client(TOKEN).strategies.preview_enable(ID)

    assert_instance_of TradersPost::StrategyTogglePreview, preview
    assert_equal 1, preview.would_change.length
    assert_equal 'b80bb774-0288-4fda-81f2-01890375a60c', preview.would_change.first.id
    assert_equal 'Momentum', preview.would_change.first.name
    seen = mock('/__requests')
    assert_equal(["POST /v1/strategies/#{ID}/enable"], seen.map { |r| "#{r['method']} #{r['path']}" })
    assert_equal({ 'dry_run' => 'true' }, seen.first['query'])
  end

  def test_a_preview_is_sent_without_an_idempotency_key_and_a_write_with_one
    sent = []
    http = ->(request) { sent << request && Typhoeus::Response.new(mock: true, code: 200, body: '{}', headers: { 'Content-Type' => 'application/json' }) }
    strategies = TradersPost::Client.new(TOKEN, http_client: http).strategies
    begin
      strategies.preview_enable(ID)
    rescue TradersPost::Error
      nil
    end
    begin
      strategies.enable(ID)
    rescue TradersPost::Error
      nil
    end

    assert_equal 2, sent.length
    assert_nil sent[0].options[:headers][:'Idempotency-Key'], 'a preview needs no key'
    refute_nil sent[1].options[:headers][:'Idempotency-Key']
  end

  def test_a_write_answered_with_a_2xx_that_cannot_be_read_has_an_unknown_outcome_and_its_key
    { 'HTML' => ['text/html', '<html>Bad gateway</html>'], 'truncated JSON' => ['application/json', '{"dry_run":false,"result":{'],
      'an empty body' => ['application/json', ''], 'another shape' => ['application/json', '{}'] }.each do |what, (type, body)|
      strategies = answering(200, type, body).strategies
      error = assert_raises(TradersPost::Error, what) { strategies.enable(ID, idempotency_key: 'signal-1') }

      assert_equal true, error.outcome_unknown?, what
      assert_equal false, error.retryable?, what
      assert_equal 'signal-1', error.idempotency_key, what
    end
  end

  def test_a_read_or_a_preview_answered_with_an_unreadable_2xx_has_no_unknown_outcome
    client = answering(200, 'text/html', '<html></html>')

    refute assert_raises(TradersPost::DecodeError) { client.account.get }.outcome_unknown?
    refute assert_raises(TradersPost::DecodeError) { client.strategies.preview_enable(ID) }.outcome_unknown?
  end

  WriteCancelled = Class.new(StandardError)

  def test_a_write_cancelled_by_an_error_raised_into_it_has_an_unknown_outcome_and_its_key
    cancel = WriteCancelled
    client = TradersPost::Client.new(TOKEN, http_client: ->(_) { raise cancel, 'stop' })
    error = assert_raises(TradersPost::ConnectionError) { client.strategies.enable(ID, idempotency_key: 'signal-1') }

    assert_equal true, error.outcome_unknown?
    assert_equal false, error.retryable?
    assert_equal 'signal-1', error.idempotency_key
    assert_includes error.message, 'WriteCancelled'
    assert_nil error.cause
    assert_raises(cancel) { client.account.get }
  end

  def test_an_interrupt_of_a_sent_write_goes_on_as_it_is_with_the_key_and_the_unknown_outcome
    [Interrupt.new, Class.new(Exception).new('stop')].each do |raised|
      client = TradersPost::Client.new(TOKEN, http_client: ->(_) { raise raised })
      caught = begin
        client.strategies.enable(ID, idempotency_key: 'signal-1')
      rescue Exception => e
        e
      end

      assert_same raised, caught
      assert_equal 'signal-1', caught.idempotency_key
      assert_equal true, caught.outcome_unknown?
    end
  end

  def test_an_interrupt_of_a_read_or_a_preview_is_left_alone
    client = TradersPost::Client.new(TOKEN, http_client: ->(_) { raise Interrupt })

    [-> { client.account.get }, -> { client.strategies.preview_enable(ID) }].each do |call|
      refute_respond_to assert_raises(Interrupt, &call), :outcome_unknown?
    end
  end

  def test_an_interrupt_while_the_answer_of_a_write_is_read_carries_the_key_too
    response = Typhoeus::Response.new(mock: true, code: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })
    response.define_singleton_method(:body) { raise Interrupt }
    client = TradersPost::Client.new(TOKEN, http_client: ->(_) { response })
    error = assert_raises(Interrupt) { client.strategies.enable(ID, idempotency_key: 'signal-1') }

    assert_equal 'signal-1', error.idempotency_key
  end

  # What was raised into a write can repeat the address or the body of the request: its class is named, its message is not kept.
  def test_no_write_cut_off_by_a_raised_error_keeps_it_as_the_cause
    client = TradersPost::Client.new(TOKEN, http_client: ->(_) { raise IOError, 'POST https://webhooks.example/hunter2 broke' })
    [-> { client.strategies.enable(ID) }, -> { client.strategies.update(ID, TradersPost::UpdateStrategyInput.new(name: 'n')) },
     -> { client.strategies.rotate_webhook(ID) }, -> { client.streaming.open }].each do |call|
      error = assert_raises(TradersPost::ConnectionError, &call)

      assert_nil error.cause
      assert_includes error.message, 'IOError'
      refute_includes error.full_message(highlight: false), 'hunter2'
    end
  end

  # An `http_client:` that raises instead of answering says nothing about what became of a write, whatever it raises: even a refusal of
  # this gem that would mean "not sent" if the gem had raised it, or an error that carries a status and a key of another call.
  def test_an_error_of_this_gem_raised_by_the_http_client_leaves_a_write_unknown_and_not_retryable
    [TradersPost::Error, TradersPost::ConnectionError, TradersPost::TimeoutError, TradersPost::AuthenticationError,
     TradersPost::ConfigurationError, TradersPost::TokenProviderError, TradersPost::InvalidArgumentError].each do |kind|
      http = lambda do |_|
        raised = kind.new('raised by the client of the caller', status: (401 if kind == TradersPost::AuthenticationError))
        raised.retryable = true
        raised.idempotency_key = 'of-another-call'
        raise raised
      end
      client = TradersPost::Client.new(TOKEN, http_client: http)
      [-> { client.strategies.enable(ID, idempotency_key: 'signal-1') }, -> { client.strategies.update(ID, TradersPost::UpdateStrategyInput.new(name: 'n'), idempotency_key: 'signal-1') }].each do |call|
        error = assert_raises(kind, &call)

        assert_equal [true, false, 'signal-1'], [error.outcome_unknown?, error.retryable?, error.idempotency_key], kind.name
      end
      [-> { client.account.get }, -> { client.strategies.preview_enable(ID) }].each do |call|
        refute_predicate assert_raises(kind, &call), :outcome_unknown?, kind.name
      end
    end
  end

  def test_a_callback_error_of_a_write_with_a_secret_names_the_class_and_keeps_no_cause
    raising = { on_response: ->(_) { raise IOError, 'read https://webhooks.example/hunter2' } }
    body = JSON.generate(dry_run: false, result: { url: 'https://webhooks.example/hunter2' }, preview: nil)
    [200, 502].each do |status|
      client = answering(status, 'application/json', status == 200 ? body : '{"detail":"Upstream."}')
      [-> { client.strategies.rotate_webhook(ID, request_options: raising) }, -> { client.streaming.open(request_options: raising) }].each do |call|
        error = assert_raises(TradersPost::CallbackError, &call)

        assert_nil error.cause, status.to_s
        assert_includes error.message, 'IOError'
        refute_includes error.full_message(highlight: false), 'hunter2'
      end
    end
    plain = assert_raises(TradersPost::CallbackError) { answering(200, 'application/json', '{}').strategies.enable(ID, request_options: raising) }
    assert_instance_of IOError, plain.cause
  end

  # A caller's `http_client:` may try more than once (Net::HTTP re-sends a DELETE by itself): the answer of its last attempt that
  # never connected says nothing about an earlier one that reached the API.
  def test_an_http_client_that_answers_a_failed_connection_leaves_a_write_unknown
    never_connected = lambda do |_|
      Typhoeus::Response.new(mock: true, code: 0, return_code: :couldnt_connect, pretransfer_time: 0, request_size: 0, size_upload: 0)
    end
    client = TradersPost::Client.new(TOKEN, http_client: never_connected)

    [-> { client.orders.cancel_all(ID) }, -> { client.strategies.enable(ID) }].each do |write|
      error = assert_raises(TradersPost::ConnectionError, &write)
      assert error.outcome_unknown?
      refute error.retryable?
      refute_includes error.message, 'could not be reached'
    end
    assert assert_raises(TradersPost::ConnectionError) { client.account.get }.retryable?
  end

  def test_a_timeout_around_a_write_still_times_out
    client = TradersPost::Client.new(TOKEN, http_client: ->(_) { Thread.stop })
    error = assert_raises(Timeout::Error) { Timeout.timeout(0.05) { client.strategies.enable(ID, idempotency_key: 'signal-1') } }

    # Ruby raises a new Timeout::Error around what was raised into the call, which says nothing of the write (the documented limit);
    # from Ruby 3.3 the one raised into the call is its cause.
    refute_respond_to error, :idempotency_key
    refute_respond_to error, :outcome_unknown?
    return if RUBY_VERSION < '3.3'

    assert_equal 'signal-1', error.cause.idempotency_key
    assert error.cause.outcome_unknown?
  end

  def answering(status, type, body)
    http = ->(_) { Typhoeus::Response.new(mock: true, code: status, body: body, headers: { 'Content-Type' => type }) }
    TradersPost::Client.new(TOKEN, http_client: http)
  end

  def test_a_streaming_session_answer_over_a_mebibyte_is_not_read_whole
    body = JSON.generate(subprotocol: 'a' * (1 << 20))

    error = assert_raises(TradersPost::ConnectionError) { answering(201, 'application/json', body).streaming.open }

    assert_includes error.message, 'larger than 1048576 bytes'
    assert_predicate error, :outcome_unknown?
  end

  def test_a_streaming_session_is_read_over_the_wire
    session = client(TOKEN).streaming.open

    refute_nil session.endpoints.market.ticket
  end

  def test_a_streaming_session_answer_over_a_mebibyte_is_cut_off_on_the_wire
    server = TCPServer.new('127.0.0.1', 0)
    written = Queue.new
    thread = Thread.new do
      socket = server.accept
      read_request(socket)
      total = 0
      begin
        socket.write("HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n")
        2048.times do
          socket.write("10000\r\n#{'a' * 65_536}\r\n")
          total += 65_536
        end
      rescue IOError, SystemCallError
        nil
      ensure
        written << total
        socket.close
      end
    end

    error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, base_url: "http://127.0.0.1:#{server.addr[1]}").streaming.open }

    assert_includes error.message, 'larger than 1048576 bytes'
    assert_predicate error, :outcome_unknown?
    assert_operator written.pop, :<, 64 << 20
  ensure
    thread&.join(5)
    server&.close
  end

  def test_the_logger_floor_of_the_gemspec_is_a_version_that_loads
    gemspec = Gem::Specification.load(File.expand_path('../traderspost.gemspec', __dir__))
    logger = gemspec.runtime_dependencies.find { |dependency| dependency.name == 'logger' }

    refute logger.requirement.satisfied_by?(Gem::Version.new('1.4.0')), 'logger 1.4.0 cannot be required'
    assert logger.requirement.satisfied_by?(Gem::Version.new('1.4.1'))
  end

  def test_an_unknown_keyword_names_the_valid_ones
    error = assert_raises(TradersPost::InvalidArgumentError) { TradersPost::Client.new(TOKEN, http_client: ->(_) {}).tickers.list(q: 'AA') }

    assert_includes error.message, 'unknown keyword :q for tickers.list'
    assert_includes error.message, 'valid keywords: query:'
    assert_includes error.message, 'did you mean query:?'
  end

  def test_an_error_of_a_write_carries_the_idempotency_key_it_was_sent_with
    timeout = ->(_) { Typhoeus::Response.new(mock: true, code: 0, return_code: :operation_timedout) }
    client = TradersPost::Client.new(TOKEN, http_client: timeout)

    given = assert_raises(TradersPost::TimeoutError) { client.strategies.enable(ID, idempotency_key: 'my-key-1') }
    generated = assert_raises(TradersPost::TimeoutError) { client.strategies.enable(ID) }
    read = assert_raises(TradersPost::TimeoutError) { client.strategies.get(ID) }

    assert_equal 'my-key-1', given.idempotency_key
    assert_match(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/, generated.idempotency_key)
    assert_nil read.idempotency_key
  end

  def test_an_uncaught_error_prints_its_status_code_and_request_id
    skip 'detailed_message needs Ruby 3.2' unless Exception.method_defined?(:detailed_message) && RUBY_VERSION >= '3.2'
    error = TradersPost::NotFoundError.new('No such strategy.', status: 404, code: 'not_found', request_id: 'req-1')

    assert_includes error.full_message(highlight: false), '(HTTP 404, not_found, request id req-1)'
    assert_equal 'No such strategy.', error.message
  end

  def test_the_methods_take_no_dry_run_and_no_unknown_keyword
    strategies = client(TOKEN).strategies

    assert_raises(TradersPost::InvalidArgumentError) { strategies.enable(ID, dry_run: true) }
    assert_raises(TradersPost::InvalidArgumentError) { strategies.list(unknown: 1) }
    assert_empty mock('/__requests')
  end

  def test_the_generated_plumbing_is_not_public
    hidden = %i[ApiClient Configuration Transport StrategiesApi StrategiesEnableOutcome StrategiesEnableWritten StrategiesEnablePreviewed
                ProxyAddress HeaderValue RedactedJson KeywordHints]

    assert_empty TradersPost.constants & hidden
    assert_raises(NameError) { TradersPost::ApiClient }
  end

  {
    401 => [TradersPost::AuthenticationError, 'unauthorized'],
    402 => [TradersPost::PaymentRequiredError, 'payment_required'],
    403 => [TradersPost::PermissionError, 'forbidden'],
    404 => [TradersPost::NotFoundError, 'not_found'],
    409 => [TradersPost::ConflictError, 'conflict'],
    422 => [TradersPost::ValidationError, 'unprocessable_content'],
    500 => [TradersPost::ServerError, 'internal_server_error'],
    502 => [TradersPost::ServerError, 'bad_gateway'],
    503 => [TradersPost::ServerError, 'service_unavailable']
  }.each do |status, (error_class, code)|
    define_method("test_a_#{status}_raises_#{error_class.name.split('::').last}") do
      error = assert_raises(error_class) { client(TOKEN).strategies.get("00000000-0000-0000-0000-000000000#{status}") }

      assert_kind_of TradersPost::Error, error
      assert_equal status, error.status
      assert_equal code, error.code
      assert_equal "The mock answers #{status} for /v1/strategies/00000000-0000-0000-0000-000000000#{status}.", error.message
      assert_equal "req-#{status}", error.request_id
      assert_instance_of TradersPost::Problem, error.problem
      assert_equal status, error.problem.status
      assert_nil error.retry_after unless [429, 503].include?(status)
      refute_includes error.message, 'application/problem+json'
    end
  end

  def test_a_validation_error_lists_the_fields
    error = assert_raises(TradersPost::ValidationError) { client(TOKEN).strategies.get('00000000-0000-0000-0000-000000000422') }

    assert_equal 1, error.errors.length
    assert_equal 'quantity', error.errors.first.field
    assert_equal 'Must be a decimal sent as a string.', error.errors.first.message
    assert_equal 1, mock('/__requests').length, 'a 422 is never retried'
  end

  def test_a_wrong_token_is_an_authentication_error_and_is_not_retried
    error = assert_raises(TradersPost::AuthenticationError) { client('wrong-token').account.get }

    assert_equal 401, error.status
    assert_equal 'invalid_token', error.code
    assert_equal 1, mock('/__requests').length
  end

  def test_a_rate_limit_error_carries_retry_after
    error = assert_raises(TradersPost::RateLimitError) { client(TOKEN).strategies.get('00000000-0000-0000-0000-000000000429') }

    assert_equal 429, error.status
    assert_equal 1, error.retry_after
    assert_predicate error, :retryable?
  end

  def test_a_write_is_not_retried_after_a_502_or_a_503_without_retry_after
    ['00000000-0000-0000-0000-000000000502', '00000000-0000-0000-0000-000000000503'].each do |id|
      mock('/__reset')
      sent = []
      http_client = lambda do |request|
        sent << request
        Typhoeus::Response.new(mock: true, code: id.end_with?('502') ? 502 : 503, body: '{}')
      end

      assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client).strategies.enable(id) }
      assert_equal 1, sent.length
    end
  end

  def test_a_write_is_not_retried_after_a_502_by_the_mock
    assert_raises(TradersPost::ServerError) { client(TOKEN).strategies.enable('00000000-0000-0000-0000-000000000502') }

    assert_equal 1, mock('/__requests').length
  end

  def test_a_write_is_not_retried_when_the_key_was_kept
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 503, headers: { 'Retry-After' => '0', 'Idempotency-Key-Kept' => 'true' }, body: '{}') }

    assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client).strategies.enable(ID) }
  end

  def test_a_redirect_is_not_followed
    followed = nil
    http_client = lambda do |request|
      followed = request.options[:followlocation]
      Typhoeus::Response.new(mock: true, code: 307, headers: { 'Location' => 'https://elsewhere.example/' }, body: '')
    end

    assert_raises(TradersPost::Error) { TradersPost::Client.new(TOKEN, http_client: http_client).account.get }

    refute followed
  end

  def test_an_unknown_outcome_is_not_retried
    body = JSON.generate(status: 503, code: 'outcome_unknown', outcome_unknown: true)
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 503, headers: { 'Retry-After' => '0' }, body: body) }

    error = assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client).strategies.enable(ID) }

    assert_equal 'outcome_unknown', error.code
  end

  def test_an_unreachable_host_is_a_connection_error
    error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, base_url: 'http://127.0.0.1:9').account.get }

    assert_nil error.status
    assert_predicate error, :retryable?
  end

  def test_an_unknown_enum_value_passes_through
    body = JSON.generate(id: ID, name: 'X', status: 'brand_new_status', timezone: 'UTC', is_active: true)
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 200, body: body, headers: { 'Content-Type' => 'application/json' }) }

    assert_equal 'brand_new_status', TradersPost::Client.new(TOKEN, http_client: http_client).account.get.status
  end

  def test_an_answer_that_is_not_json_is_a_decode_error
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 200, body: '<html>', headers: { 'Content-Type' => 'application/json' }) }

    error = assert_raises(TradersPost::DecodeError) { TradersPost::Client.new(TOKEN, http_client: http_client).account.get }

    assert_kind_of TradersPost::Error, error
    assert_equal 200, error.status
  end

  def test_a_2xx_read_without_an_object_is_a_decode_error_and_never_nil
    ['', 'null', '[]', ' '].each do |body|
      client = answering(200, 'application/json', body)

      [-> { client.account.get }, -> { client.strategies.list }, -> { client.strategies.preview_enable(ID) }].each do |call|
        error = assert_raises(TradersPost::DecodeError, body.inspect, &call)

        assert_equal 200, error.status, body.inspect
        refute_predicate error, :outcome_unknown?, body.inspect
      end
    end
  end

  def test_an_empty_idempotency_key_is_replaced_with_a_new_one
    sent = []
    http = lambda do |request|
      sent << request.options[:headers].find { |name, _| name.to_s.casecmp?('idempotency-key') }&.last
      Typhoeus::Response.new(mock: true, code: 500, body: '{}')
    end
    strategies = TradersPost::Client.new(TOKEN, http_client: http).strategies

    errors = [{ idempotency_key: '' }, { idempotency_key: '  ' }, { request_options: { idempotency_key: '' } }].map do |options|
      assert_raises(TradersPost::ServerError) { strategies.enable(ID, **options) }
    end

    assert(sent.all? { |key| key.to_s.match?(/\A\h{8}-\h{4}-\h{4}-\h{4}-\h{12}\z/) }, sent.inspect)
    assert_equal sent, errors.map(&:idempotency_key)
    assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http).account.get(request_options: { idempotency_key: '' }) }
    assert_nil sent.last, 'a read carries no Idempotency-Key'
  end

  def test_a_timeout_must_be_finite_and_a_huge_one_is_capped
    sent = []
    http = lambda do |request|
      sent << request.options[:timeout]
      Typhoeus::Response.new(mock: true, code: 500, body: '{}')
    end

    [Float::INFINITY, Float::NAN].each do |timeout|
      assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new(TOKEN, timeout: timeout) }
      assert_raises(TradersPost::InvalidArgumentError) { TradersPost::Client.new(TOKEN, http_client: http).account.get(request_options: { timeout: timeout }) }
    end
    assert_empty sent

    [[{ timeout: 1e30 }, {}], [{}, { request_options: { timeout: 10**30 } }]].each do |client_options, call_options|
      assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http, **client_options).account.get(**call_options) }
    end
    assert_equal [86_400, 86_400], sent

    # The real library takes the capped value too.
    error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, base_url: 'http://127.0.0.1:1', timeout: 1e30).account.get }
    assert_predicate error, :retryable?
  end

  def test_a_member_this_version_does_not_know_in_the_errors_of_a_problem_keeps_every_entry
    body = JSON.generate(status: 422, code: 'validation_failed', title: 'Unprocessable Content', errors: [
                           { field: 'name', message: 'Too long.', limit: 10 },
                           { code: 'bad_action', title: 'Bad action', description: 'Unknown.', line: 3 }
                         ])
    error = assert_raises(TradersPost::ValidationError) { answering(422, 'application/problem+json', body).account.get }

    assert_equal([TradersPost::FieldError, TradersPost::SignalError], error.errors.map(&:class))
    assert_equal 'name', error.errors.first.field
    assert_equal 'bad_action', error.errors.last.code
  end

  def test_a_value_the_api_methods_refuse_is_an_invalid_argument_with_a_readable_message
    error = assert_raises(TradersPost::InvalidArgumentError) { client(TOKEN).strategies.list(limit: 100_000) }

    assert_equal 'limit must be smaller than or equal to 100.', error.message
    assert_nil error.status
    assert_empty mock('/__requests')
  end

  def test_the_models_load_without_validation_and_enums_are_plain_strings
    input = TradersPost::CreateStrategyInput.new(name: '')

    assert_equal '', input.name
    refute_respond_to input, :valid?
    assert_equal 'sideways', TradersPost::CreateOrderInput.new(side: 'sideways').side
  end

  def test_a_list_given_as_an_array_is_joined
    sent = []
    http_client = ->(request) { sent << request && Typhoeus::Response.new(mock: true, code: 500, body: '{}') }

    assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client).quotes.list('acct', %w[AAPL MSFT]) }

    assert_includes sent.first.base_url + sent.first.options[:params].to_s, 'AAPL,MSFT'
    assert_includes sent.first.base_url, '/v1/connection-accounts/acct/quotes'
  end

  def test_with_response_answers_the_status_headers_and_whether_the_answer_was_replayed
    answer = lambda do |_request|
      Typhoeus::Response.new(
        mock: true, code: 200, body: JSON.generate(dry_run: false, result: { id: ID, enabled: true, changed: false }, preview: nil),
        headers: { 'Content-Type' => 'application/json', 'X-Request-Id' => 'req-9', 'Idempotent-Replayed' => 'true' }
      )
    end
    response = TradersPost::Client.new(TOKEN, http_client: answer).with_response.strategies.enable(ID)

    assert_instance_of TradersPost::Response, response
    assert_equal true, response.data.enabled
    assert_equal 200, response.status
    assert_equal 'req-9', response.request_id
    assert_predicate response, :idempotent_replayed?
  end

  def test_with_response_wraps_the_bulk_writes_and_their_previews_and_leaves_list_all_an_enumerator
    client = lambda do |dry_run|
      result = { closed: [], canceled: [], failed: [] }
      body = JSON.generate(dry_run: dry_run, result: dry_run ? nil : result, preview: dry_run ? result : nil)
      TradersPost::Client.new(TOKEN, http_client: stubbed(body: body)).with_response
    end

    { close_all: false, preview_close_all: true }.each { |name, dry| assert_instance_of TradersPost::Response, client.call(dry).positions.public_send(name, ID), name.to_s }
    { cancel_all: false, preview_cancel_all: true }.each { |name, dry| assert_instance_of TradersPost::Response, client.call(dry).orders.public_send(name, ID), name.to_s }
    assert_kind_of Enumerator, client.call(false).strategies.list_all
  end

  # The API reads a `+` in a path as a plus, not as a space, so an option symbol goes as `%20`.
  def test_a_space_in_any_path_parameter_is_sent_as_percent_20_and_a_plus_as_percent_2b
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: stubbed(status: 422, body: '{}', sent: sent))
    symbol = 'AAPL 260116C200'

    [-> { client.positions.get(ID, symbol) }, -> { client.positions.close(ID, symbol) }, -> { client.positions.preview_close(ID, symbol) },
     -> { client.positions.get('a b', 'C+D') }, -> { client.orders.get('a b', 'c d') }].each do |call|
      assert_raises(TradersPost::ValidationError, &call)
    end

    paths = sent.map { |request| URI(request.base_url).path }
    paths.first(3).each { |path| assert_equal "/v1/connection-accounts/#{ID}/positions/AAPL%20260116C200", path }
    assert_equal '/v1/connection-accounts/a%20b/positions/C%2BD', paths[3]
    assert_equal '/v1/connection-accounts/a%20b/orders/c%20d', paths[4]
  end

  # ActiveSupport serializes any object through `as_json`: its own walks a Hash of the instance variables, however deep. The script
  # stands in for it in a process of its own.
  def test_no_client_resource_or_provider_shows_the_token_under_an_as_json_that_reads_instance_variables
    script = <<~RUBY
      require 'json'
      class Object
        def as_json(*) = instance_variables.to_h { |name| [name, instance_variable_get(name).as_json] }
      end
      class String
        def as_json(*) = self
      end
      class Hash
        def as_json(*) = transform_values(&:as_json)
      end
      class Array
        def as_json(*) = map(&:as_json)
      end
      require 'traderspost'
      client = TradersPost::Client.new('#{TOKEN}')
      provided = TradersPost::Client.new(token_provider: -> { '#{TOKEN}' })
      objects = [client, provided, client.with_response, client.orders, client.streaming, client.with_response.orders]
      print JSON.generate(objects.map(&:as_json))
    RUBY
    output = IO.popen([RbConfig.ruby, *$LOAD_PATH.flat_map { |path| ['-I', path] }, '-e', script], err: %i[child out], &:read)

    assert output.start_with?('['), output
    refute_includes output, TOKEN
  end

  # Ruby 3.1 has no `Exception#detailed_message`; a reporter that asks `respond_to?` must still get an answer.
  def test_detailed_message_answers_on_a_ruby_without_exception_detailed_message
    script = <<~RUBY
      Exception.send(:remove_method, :detailed_message) if Exception.method_defined?(:detailed_message)
      require 'traderspost'
      print TradersPost::ServerError.new('boom', status: 500).detailed_message, '|', TradersPost::OAuthError.new(code: 'invalid_grant').detailed_message
    RUBY
    output = IO.popen([RbConfig.ruby, *$LOAD_PATH.flat_map { |path| ['-I', path] }, '-e', script], err: %i[child out], &:read)

    assert_equal "boom\n(HTTP 500)|oauth invalid_grant", output
  end

  def test_tls_and_proxy_options_reach_the_request_and_the_checks_are_always_on
    sent = []
    http_client = ->(request) { sent << request && account_response }
    TradersPost::Client.new(TOKEN, http_client: http_client, ca_file: __FILE__, proxy: 'http://proxy:3128').account.get

    options = sent.first.options
    assert_equal __FILE__, options[:cainfo]
    assert_equal 'http://proxy:3128', options[:proxy]
    assert_equal true, options[:ssl_verifypeer]
    assert_equal 2, options[:ssl_verifyhost]
  end

  def test_an_error_page_that_is_not_a_problem_still_has_a_message_and_a_request_id
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 500, headers: { 'Request-Id' => 'edge-1' }, body: '<html>boom</html>') }

    error = assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client).account.get }

    assert_match(/\AHTTP 500/, error.message)
    assert_equal 'edge-1', error.request_id
    assert_nil error.problem
  end

  def test_models_have_to_h_to_json_and_a_readable_inspect
    input = TradersPost::CreateStrategyInput.new(name: 'Momentum')

    assert_equal({ name: 'Momentum' }, input.to_h)
    assert_equal '{"name":"Momentum"}', input.to_json
    assert_equal '#<TradersPost::CreateStrategyInput name="Momentum">', input.inspect
  end

  def test_a_signals_payload_is_read_with_snake_case_symbol_keys
    signal = TradersPost::Signal.allocate
    signal.instance_variable_set(:@payload, { 'orderType' => 'limit', 'limitPrice' => '1.5', 'time' => 'x' })

    assert_equal({ order_type: 'limit', limit_price: '1.5', time: 'x' }, signal.payload_attributes)
  end

  def test_the_base_url_is_never_read_from_the_environment
    previous = ENV.fetch('TRADERSPOST_BASE_URL', nil)
    ENV['TRADERSPOST_BASE_URL'] = 'http://127.0.0.1:1'
    sent = []

    TradersPost::Client.new(TOKEN, http_client: ->(request) { sent << request && account_response }).account.get

    assert_equal 'https://api.traderspost.io/v1/account', sent.first.base_url
  ensure
    previous.nil? ? ENV.delete('TRADERSPOST_BASE_URL') : ENV['TRADERSPOST_BASE_URL'] = previous
  end

  def test_a_custom_ca_file_is_trusted_and_without_it_the_failure_says_so
    with_tls_server do |port, ca_file|
      url = "https://127.0.0.1:#{port}"

      error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, base_url: url).account.get }
      assert_match(/TLS verification failed/, error.message)
      assert_equal 'Stubbed', TradersPost::Client.new(TOKEN, base_url: url, ca_file: ca_file).account.get.name
    end
  end

  def test_there_is_no_switch_to_skip_the_tls_checks
    assert_raises(ArgumentError) { TradersPost::Client.new(TOKEN, verify_ssl: false) }
    assert_raises(ArgumentError) { TradersPost::Client.from_env(token: TOKEN, verify_ssl: false) }
    assert_raises(ArgumentError) { TradersPost::Client.new(TOKEN, http_client: ->(_) {}).stream(market: %w[AAPL], verify_ssl: false) }
    assert_raises(ArgumentError) { TradersPost::Stream.open_socket(URI('wss://localhost:1/stream/market'), verify_ssl: false) }
    with_tls_server do |port, _ca_file|
      error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, base_url: "https://127.0.0.1:#{port}").account.get }
      refute_includes error.message, 'verify_ssl'
    end
  end

  def test_the_request_goes_through_the_proxy
    proxy = TCPServer.new('127.0.0.1', 0)
    seen = []
    thread = Thread.new do
      socket = proxy.accept
      seen << read_request(socket)
      respond(socket)
    end

    account = TradersPost::Client.new(TOKEN, base_url: 'http://api.invalid', proxy: "http://127.0.0.1:#{proxy.addr[1]}").account.get

    assert_equal 'Stubbed', account.name
    assert_match(%r{\AGET http://api\.invalid/v1/account }, seen.first)
  ensure
    thread&.join(5)
    proxy&.close
  end

  def test_loading_the_gem_prints_no_warnings
    output = `ruby -w -I lib -e 'require "traderspost"' 2>&1`.lines.grep(/traderspost/).reject { |line| line.include?('/gems/') }

    assert_empty output
  end

  def test_a_token_is_required_at_construction
    previous = ENV.delete('TRADERSPOST_TOKEN')

    error = assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new }
    assert_match(/TRADERSPOST_TOKEN/, error.message)
    assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new('') }
  ensure
    ENV['TRADERSPOST_TOKEN'] = previous unless previous.nil?
  end

  def test_a_token_with_a_line_break_is_trimmed_or_refused_and_no_error_repeats_it
    listener = TCPServer.new('127.0.0.1', 0)
    base_url = "http://127.0.0.1:#{listener.addr[1]}"
    listener.close

    # a token read from a file ends in a line break: trimmed, so the call reaches the closed port
    error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new("tp_secret\n", base_url: base_url).account.get }
    refute_includes error.full_message, 'tp_secret'
    error = assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new("tp_secret\r\nX-Injected: 1", base_url: base_url) }
    refute_includes error.full_message, 'tp_secret'
  end

  def test_a_token_that_is_not_printable_ascii_is_refused_at_construction_and_from_a_provider
    sent = []
    ["tp_secret\u00e9", "tp_secret\tx", "tp_secret\xff".dup.force_encoding(Encoding::UTF_8), "tp_secret\nx"].each do |token|
      error = assert_raises(TradersPost::ConfigurationError, token.inspect) { TradersPost::Client.new(token) }
      refute_includes error.full_message, 'tp_secret'
      with_environment('TRADERSPOST_TOKEN' => token) { assert_raises(TradersPost::ConfigurationError, token.inspect) { TradersPost::Client.new } }

      client = TradersPost::Client.new(token_provider: -> { token }, http_client: stubbed(sent: sent))
      error = assert_raises(TradersPost::TokenProviderError, token.inspect) { client.orders.cancel(ID, ID) }
      refute_predicate error, :outcome_unknown?
      refute_includes error.full_message, 'tp_secret'
    end
    assert_empty sent
  end

  def test_a_user_agent_that_is_not_printable_ascii_is_refused_at_construction_by_the_client_and_the_oauth_helpers
    ["app/1\r\nX-Injected: 1", "app/1\n", "app/\u00e9", "app/\xff".dup.force_encoding(Encoding::UTF_8)].each do |agent|
      assert_raises(TradersPost::ConfigurationError, agent.inspect) { TradersPost::Client.new(TOKEN, user_agent: agent) }
      assert_raises(TradersPost::ConfigurationError, agent.inspect) { TradersPost::OAuth.new(user_agent: agent) }
    end
  end

  def test_a_plus_in_a_query_value_is_sent_as_percent_2b
    sent = []
    Typhoeus::Expectation.clear
    Typhoeus.stub(/./) do |request|
      sent << request.url
      Typhoeus::Response.new(mock: true, code: 200, headers: { 'Content-Type' => 'application/json' }, body: '{"data":[],"pagination":{"has_more":false}}')
    end
    TradersPost::Client.new(TOKEN).signals.list(symbol: 'A+B C', start: '2026-01-01T00:00:00+02:00', cursor: 'a+b')

    assert_includes sent.fetch(0), 'symbol=A%2BB%20C&start=2026-01-01T00%3A00%3A00%2B02%3A00&cursor=a%2Bb'
  ensure
    Typhoeus::Expectation.clear
  end

  # A server that accepts and never speaks: the TLS handshake never ends, so no byte of the request leaves.
  def test_a_write_whose_connection_never_opens_is_not_of_unknown_outcome
    server = TCPServer.new('127.0.0.1', 0)
    client = TradersPost::Client.new(TOKEN, base_url: "https://127.0.0.1:#{server.addr[1]}", timeout: 0.3)

    [-> { client.orders.cancel(ID, ID) }, -> { client.strategies.enable(ID, request_options: { timeout: 0.25 }) }].each do |call|
      error = assert_raises(TradersPost::TimeoutError, &call)
      refute_predicate error, :outcome_unknown?
      assert_predicate error, :retryable?
    end
  ensure
    server&.close
  end

  # What libcurl reports, as measured. The libcurl of macOS (8.7.1) says `request_size` 0 for every request, sent or not: only
  # `pretransfer_time` 0 says that no request began.
  SENT_AS_MACOS_REPORTS_IT = { request_size: 0, size_upload: 7.0, pretransfer_time: 0.000227, connect_time: 0.000207 }.freeze
  NOT_SENT = { request_size: 0, size_upload: 0.0, pretransfer_time: 0.0 }.freeze
  UNSENT_CODES = %i[operation_timedout couldnt_resolve_host couldnt_resolve_proxy couldnt_connect ssl_connect_error peer_failed_verification].freeze

  # The default transport, with libcurl's report of the request made up.
  def reporting(**options)
    on_the_wire(Typhoeus::Response.new(mock: true, code: 0, **options))
  end

  def on_the_wire(response)
    Typhoeus::Expectation.clear
    Typhoeus.stub(/./).and_return(response)
    TradersPost::Client.new(TOKEN)
  end

  def order_writes(client)
    order = TradersPost::CreateOrderInput.new(symbol: 'AAPL', side: 'buy', order_type: 'market', quantity: '1')
    [-> { client.orders.create(ID, order) }, -> { client.orders.cancel_all(ID) }, -> { client.strategies.enable(ID) }]
  end

  def test_a_write_that_libcurl_does_not_prove_unsent_is_of_unknown_outcome
    {
      'timed out after it was sent' => { return_code: :operation_timedout, **SENT_AS_MACOS_REPORTS_IT },
      'a stalled body' => { return_code: :operation_timedout, **SENT_AS_MACOS_REPORTS_IT, response_code: 201, response_body: '{' },
      'a reused connection that died, then a refused one' => { return_code: :couldnt_connect, request_size: 0, size_upload: 0.0, pretransfer_time: 0.000052 },
      'a reused connection that died, then a handshake that stalled' => { return_code: :operation_timedout, request_size: 0, size_upload: 0.0, pretransfer_time: 0.000019 },
      'no pretransfer_time' => { return_code: :operation_timedout, request_size: 0 },
      'no numbers at all' => { return_code: :couldnt_connect },
      'request bytes counted though nothing began' => { return_code: :operation_timedout, **NOT_SENT, request_size: 191 },
      'uploaded bytes counted though nothing began' => { return_code: :couldnt_connect, **NOT_SENT, size_upload: 7.0 },
      'a status though nothing began' => { return_code: :operation_timedout, **NOT_SENT, response_code: 201 },
      'a reset' => { return_code: :recv_error, **NOT_SENT }
    }.each do |label, report|
      order_writes(reporting(**report)).each do |call|
        error = assert_raises(TradersPost::ConnectionError, TradersPost::TimeoutError, label, &call)

        assert_equal [true, false], [error.outcome_unknown?, error.retryable?], label
      end
    end
  end

  def test_a_write_that_libcurl_proves_unsent_is_retryable
    UNSENT_CODES.each do |code|
      order_writes(reporting(return_code: code, **NOT_SENT)).each do |call|
        error = assert_raises(TradersPost::ConnectionError, TradersPost::TimeoutError, code.to_s, &call)

        assert_equal [false, true], [error.outcome_unknown?, error.retryable?], code.to_s
      end
    end
  end

  # The rule against the libcurl of this machine: the server reads an order and never answers, or stalls its body.
  def test_an_order_a_server_read_and_did_not_answer_is_of_unknown_outcome
    ['', "HTTP/1.1 201 Created\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{"].each do |answer|
      server = TCPServer.new('127.0.0.1', 0)
      api = Thread.new do
        socket = server.accept
        socket.readpartial(65_536)
        socket.write(answer)
        sleep
      end
      client = TradersPost::Client.new(TOKEN, base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 0.3)
      error = assert_raises(TradersPost::TimeoutError, answer) { client.orders.cancel_all(ID) }

      assert_equal [true, false], [error.outcome_unknown?, error.retryable?], answer
    ensure
      api&.kill
      server&.close
    end
  end

  # libcurl sends a request again over a new connection when the reused one dies, so a refused second try was still sent once.
  def test_a_write_sent_on_a_reused_connection_that_died_is_of_unknown_outcome
    { 'DELETE' => ->(client) { client.positions.close(ID, 'AAPL') },
      'POST' => ->(client) { client.strategies.enable(ID) } }.each do |verb, write|
      server = TCPServer.new('127.0.0.1', 0)
      port = server.addr[1]
      written = nil
      api = Thread.new do
        socket = server.accept
        socket.readpartial(65_536)
        socket.write("HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\n{}")
        written = socket.readpartial(65_536)
        server.close
        socket.close
      end
      client = TradersPost::Client.new(TOKEN, base_url: "http://127.0.0.1:#{port}", timeout: 5)
      assert_raises(TradersPost::NotFoundError) { client.orders.get(ID, ID) }

      error = assert_raises(TradersPost::ConnectionError) { write.call(client) }
      api.join
      assert_equal :couldnt_connect, error.return_code
      assert written.start_with?("#{verb} ")
      assert_predicate error, :outcome_unknown?
      refute_predicate error, :retryable?
    end
  end

  # With the API still listening, libcurl's second try does reach it: the same Idempotency-Key is what stops it being applied twice.
  def test_a_write_libcurl_sends_again_carries_the_same_key_and_is_of_unknown_outcome_without_an_answer
    server = TCPServer.new('127.0.0.1', 0)
    sent = []
    api = Thread.new do
      socket = server.accept
      socket.readpartial(65_536)
      socket.write("HTTP/1.1 404 Not Found\r\nContent-Length: 2\r\n\r\n{}")
      sent << socket.readpartial(65_536)
      socket.close
      socket = server.accept
      sent << socket.readpartial(65_536)
      socket.close
    end
    client = TradersPost::Client.new(TOKEN, base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 5)
    assert_raises(TradersPost::NotFoundError) { client.orders.get(ID, ID) }

    error = assert_raises(TradersPost::ConnectionError) { client.positions.close(ID, 'AAPL') }
    api.join
    assert_equal [error.idempotency_key] * 2, sent.map { |request| request[/^Idempotency-Key: (\S+)/i, 1] }
    assert_predicate error, :outcome_unknown?
    refute_predicate error, :retryable?
  ensure
    server&.close
  end

  def test_an_on_response_callback_that_raises_after_a_write_keeps_the_key_and_says_what_is_unknown
    boom = ->(_info) { raise TradersPost::InvalidArgumentError, 'secret-in-callback' }
    { [200, 'strategies.enable'] => true, [200, 'positions.close'] => true, [422, 'strategies.enable'] => false,
      [500, 'positions.close'] => true }.each do |(status, call), unknown|
      client = TradersPost::Client.new(TOKEN, http_client: stubbed(status: status, body: '{}'))
      resource, verb = call.split('.')
      args = { 'strategies' => [ID], 'positions' => [ID, 'AAPL'] }.fetch(resource)
      error = assert_raises(TradersPost::CallbackError, "#{status} #{call}") do
        client.public_send(resource).public_send(verb, *args, request_options: { on_response: boom })
      end

      assert_equal unknown, error.outcome_unknown?, "#{status} #{call}"
      refute_predicate error, :retryable?
      assert_equal status, error.status
      refute_nil error.idempotency_key
      assert_instance_of TradersPost::InvalidArgumentError, error.cause
      refute_includes error.message, 'secret-in-callback'
    end
  end

  def test_a_callback_error_on_a_refused_write_keeps_the_problem_of_the_api
    body = JSON.generate(code: 'validation_failed', detail: 'Refused.', request_id: 'req_123', errors: [{ field: 'name', message: 'taken' }])
    client = TradersPost::Client.new(TOKEN, http_client: stubbed(status: 422, body: body))
    error = assert_raises(TradersPost::CallbackError) { client.strategies.enable(ID, request_options: { on_response: ->(_) { raise IOError } }) }

    assert_equal %w[validation_failed req_123], [error.code, error.request_id]
    assert_equal 'Refused.', error.problem.detail
    assert_equal body, error.body
  end

  # A read and a preview change nothing, so what the callback raised is all there is to say.
  def test_what_an_on_response_callback_raises_after_a_read_or_a_preview_passes_through_unchanged
    # the last reads like a refusal of the generated code, which the gem translates
    [IOError.new('boom'), TradersPost::InvalidArgumentError.new('mine'), ArgumentError.new('invalid value for Integer(): "x"')].each do |raised|
      [200, 422].each do |status|
        client = TradersPost::Client.new(TOKEN, http_client: stubbed(status: status, body: '{}'))
        [-> { client.account.get(request_options: { on_response: ->(_) { raise raised } }) },
         -> { client.positions.preview_close(ID, 'AAPL', request_options: { on_response: ->(_) { raise raised } }) }].each do |call|
          assert_same raised, assert_raises(raised.class, &call)
        end
      end
    end
  end

  def test_a_gzipped_answer_is_read_whatever_else_its_content_encoding_names
    zipped = lambda do |text|
      out = StringIO.new.binmode
      writer = Zlib::GzipWriter.new(out)
      writer.write(text)
      writer.close
      out.string
    end
    ['gzip', 'identity, gzip'].each do |encoding|
      body = zipped.call(JSON.generate(outcome_unknown: true, detail: 'Gzipped detail.'))
      server = TCPServer.new('127.0.0.1', 0)
      head = nil
      api = Thread.new do
        socket = server.accept
        head = socket.readpartial(65_536)
        socket.write("HTTP/1.1 422 Unprocessable\r\nContent-Type: application/problem+json\r\nContent-Encoding: #{encoding}\r\n" \
                     "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n")
        socket.write(body)
        socket.close
      end
      client = TradersPost::Client.new(TOKEN, base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 5)
      error = assert_raises(TradersPost::ValidationError, encoding) { client.strategies.enable(ID) }
      api.join
      server.close

      assert_match(/^Accept-Encoding: gzip\r$/i, head)
      assert_equal 'Gzipped detail.', error.message, encoding
      assert_predicate error, :outcome_unknown?
    end
  end

  # libcurl reports an unpackable body as its own failure, after the status line arrived: the status is what the API said.
  def test_an_error_answer_whose_body_cannot_be_unpacked_keeps_its_status
    zipped = StringIO.new.binmode.tap { |out| Zlib::GzipWriter.new(out).tap { |writer| writer.write('{"detail":"why it was not done"}' * 40) }.close }.string
    bodies = { 'empty' => '', 'plain text' => 'upstream error', 'cut gzip' => zipped.byteslice(0, zipped.bytesize / 2) }
    answer = nil
    server = TCPServer.new('127.0.0.1', 0)
    api = Thread.new do
      loop do
        socket = server.accept
        socket.readpartial(65_536)
        socket.write(answer)
        socket.close
      end
    end
    client = TradersPost::Client.new(TOKEN, base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 5)

    %w[gzip deflate br made-up].product(bodies.keys).each do |encoding, name|
      reply = lambda do |status, more = ''|
        answer = "HTTP/1.1 #{status} X\r\n#{more}Content-Type: application/problem+json\r\nContent-Encoding: #{encoding}\r\n" \
                 "Content-Length: #{bodies[name].bytesize}\r\nConnection: close\r\n\r\n#{bodies[name]}".b
      end
      [408, 409, 500, 502, 503, 504].each do |status|
        reply.call(status)
        error = assert_raises(TradersPost::Error, "#{encoding} #{name} #{status}") { client.orders.cancel(ID, 'o1', idempotency_key: 'k') }

        assert_equal [status, true, false, 'k'], [error.status, error.outcome_unknown?, error.retryable?, error.idempotency_key], "#{encoding} #{name} #{status}"
      end
      # the unread body may have said that the outcome is unknown: no write is advised to repeat, a Retry-After or not
      [500, 502, 503, 504].each do |status|
        reply.call(status, "Retry-After: 1\r\n")
        error = assert_raises(TradersPost::ServerError, "#{encoding} #{name} #{status}") { client.strategies.enable(ID, idempotency_key: 'k') }

        assert_equal [status, true, false, 'k'], [error.status, error.outcome_unknown?, error.retryable?, error.idempotency_key], "enable #{encoding} #{name} #{status}"
      end
      reply.call(422)
      refusal = assert_raises(TradersPost::ValidationError, "#{encoding} #{name}") { client.orders.cancel(ID, 'o1') }
      assert_equal [422, false], [refusal.status, refusal.outcome_unknown?], "#{encoding} #{name}"
      reply.call(401)
      read = assert_raises(TradersPost::AuthenticationError, "#{encoding} #{name}") { client.account.get }
      refute_predicate read, :retryable?, "#{encoding} #{name}"
    end
    # one that unpacks is read as it says
    whole = StringIO.new.binmode.tap { |out| Zlib::GzipWriter.new(out).tap { |writer| writer.write('{"detail":"busy"}') }.close }.string
    answer = "HTTP/1.1 503 X\r\nRetry-After: 1\r\nContent-Type: application/problem+json\r\nContent-Encoding: gzip\r\n" \
             "Content-Length: #{whole.bytesize}\r\nConnection: close\r\n\r\n".b + whole
    assert_predicate assert_raises(TradersPost::ServerError) { client.strategies.enable(ID) }, :retryable?
  ensure
    api&.kill
    server&.close
  end

  # An error page is not the API's: its bytes may be no UTF-8 at all, and the order's answer is still the status.
  def test_an_error_page_in_bytes_that_are_not_utf_8_is_an_unknown_outcome_with_its_key
    pages = { 'latin-1' => "\xC9chec".b, 'utf-16' => "\uFEFF<html>".encode(Encoding::UTF_16LE).b }
    zipped = ->(text) { StringIO.new.binmode.tap { |out| Zlib::GzipWriter.new(out).tap { |writer| writer.write(text) }.close }.string }
    check = lambda do |client, name|
      error = assert_raises(TradersPost::ServerError, name) { client.orders.cancel(ID, 'o1', idempotency_key: 'k') }

      assert_equal [502, true, false, 'k'], [error.status, error.outcome_unknown?, error.retryable?, error.idempotency_key], name
    end

    pages.each do |name, page|
      body = zipped.call(page)
      server = TCPServer.new('127.0.0.1', 0)
      api = Thread.new do
        socket = server.accept
        socket.readpartial(65_536)
        socket.write("HTTP/1.1 502 Bad Gateway\r\nContent-Encoding: gzip\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n".b + body)
        socket.close
      end
      check.call(TradersPost::Client.new(TOKEN, base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 5), name)
      api.join
      server.close
    end
    # an `http_client:` that hands over what it did not unpack
    %w[ASCII-8BIT UTF-8].each do |encoding|
      packed = ->(_) { Typhoeus::Response.new(mock: true, code: 502, body: "\x8b\x00\xff\xfe".dup.force_encoding(encoding), headers: { 'Content-Encoding' => 'br' }) }
      check.call(TradersPost::Client.new(TOKEN, http_client: packed), "br #{encoding}")
    end
  end

  def test_a_header_name_that_is_empty_or_not_a_token_is_refused_before_anything_is_sent
    ['', :'', 'X Trace', 'X-Trace:', "X\tTrace", 'X(1)', 'a/b', '"x"'].each do |name|
      sent = []
      client = TradersPost::Client.new(TOKEN, http_client: stubbed(sent: sent))
      error = assert_raises(TradersPost::InvalidArgumentError, name.inspect) { client.account.get(request_options: { headers: { name => 'v' } }) }

      assert_match(/header name/, error.message, name.inspect)
      assert_empty sent
    end
    client = TradersPost::Client.new(TOKEN, http_client: stubbed)
    client.account.get(request_options: { headers: { "X-Trace_Id.1!#$%&'*+^`|~" => 'v', 'x-b3' => '1' } })
  end

  def test_a_base_url_with_a_query_or_a_fragment_is_refused
    ['https://api.example?x=1', 'https://api.example/v?', 'https://api.example#f', 'http://127.0.0.1:9/#'].each do |url|
      error = assert_raises(TradersPost::ConfigurationError, url) { TradersPost::Client.new(TOKEN, base_url: url) }
      assert_match(/query or fragment/, error.message)
    end
  end

  def test_a_host_header_of_the_caller_is_refused
    ['Host', 'host', :HOST].each do |name|
      sent = []
      client = TradersPost::Client.new(TOKEN, http_client: stubbed(sent: sent))

      assert_raises(TradersPost::InvalidArgumentError, name.inspect) { client.account.get(request_options: { headers: { name => 'evil.example' } }) }
      assert_empty sent
    end
  end

  # A write that was answered and then cut off was reached: the message must not say otherwise.
  def test_the_error_of_a_cut_answer_says_that_no_whole_answer_arrived
    ["HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{", ''].each do |sent_back|
      server = TCPServer.new('127.0.0.1', 0)
      api = Thread.new do
        socket = server.accept
        socket.readpartial(65_536)
        socket.write(sent_back)
        socket.close
      end
      client = TradersPost::Client.new(TOKEN, base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 5)
      error = assert_raises(TradersPost::ConnectionError) { client.strategies.enable(ID) }
      api.join
      server.close

      assert_match(/\ANo whole answer arrived from the API/, error.message)
      assert_predicate error, :outcome_unknown?
    end
    down = reporting(return_code: :couldnt_connect, **NOT_SENT)
    assert_match(/could not be reached/, assert_raises(TradersPost::ConnectionError) { down.account.get }.message)
  end

  def test_a_decode_error_keeps_the_headers_of_the_answer
    answer = ->(_) { Typhoeus::Response.new(mock: true, code: 200, body: 'nope', headers: { 'Content-Type' => 'application/json', 'X-Request-Id' => 'req_9', 'Retry-After' => '3' }) }
    error = assert_raises(TradersPost::DecodeError) { TradersPost::Client.new(TOKEN, http_client: answer).account.get }

    assert_equal 'req_9', error.headers['X-Request-Id']
    assert_equal ['req_9', 3.0], [error.request_id, error.retry_after]
  end

  def test_a_decode_error_keeps_the_body_and_nothing_it_prints_repeats_it
    { 'text/html' => '<html>trader@example.com</html>', 'application/json' => '{"email":"trader@example.com",}',
      'application/json; charset=utf-8' => '"trader@example.com"' }.each do |type, body|
      error = assert_raises(TradersPost::DecodeError, body) { answering(200, type, body).account.get }

      assert_equal body, error.body
      refute_includes error.full_message(highlight: false), 'trader@example.com'
    end
  end

  def test_a_write_answered_without_its_result_keeps_the_body_and_headers
    body = JSON.generate(dry_run: true, result: nil, preview: nil)
    http = ->(_) { Typhoeus::Response.new(mock: true, code: 200, body: body, headers: { 'Content-Type' => 'application/json', 'X-Request-Id' => 'req_9', 'Retry-After' => '3' }) }
    error = assert_raises(TradersPost::DecodeError) { TradersPost::Client.new(TOKEN, http_client: http).strategies.enable(ID) }

    assert_equal body, error.body
    assert_equal ['req_9', 'req_9', 3.0], [error.headers['X-Request-Id'], error.request_id, error.retry_after]
  end

  def test_a_failed_write_whose_body_has_an_unexpected_status_member_keeps_its_outcome_and_key
    ['{"status":false,"message":"upstream error"}', '{"status":{"code":502}}', '{"broker_status":[1]}'].each do |body|
      [->(client) { client.positions.close(ID, 'AAPL') }, ->(client) { client.strategies.enable(ID) }].each do |call|
        error = assert_raises(TradersPost::ServerError, body) { call.(answering(502, 'application/json', body)) }

        assert_predicate error, :outcome_unknown?
        refute_nil error.idempotency_key
        assert_nil error.problem
      end
    end
  end

  def test_a_403_whose_body_is_not_an_object_names_no_scopes
    ['[1]', '5', '"forbidden"', 'null'].each do |body|
      error = assert_raises(TradersPost::PermissionError, body) { answering(403, 'application/json', body).account.get }

      assert_equal [], error.required_scopes, body
    end
  end

  # The server answers a repeated rotate-webhook with its success and without the new address: a blank one must never be handed on.
  def rotated(result, replayed:)
    headers = { 'Content-Type' => 'application/json', 'X-Request-Id' => 'req_9' }
    headers['Idempotent-Replayed'] = 'true' if replayed
    calls = []
    body = JSON.generate(dry_run: false, result: result, preview: nil)
    [TradersPost::Client.new(TOKEN, http_client: ->(request) { calls << request && Typhoeus::Response.new(mock: true, code: 200, body: body, headers: headers) }), calls]
  end

  def test_a_replayed_webhook_rotation_without_the_address_raises_and_says_it_was_applied
    client, calls = rotated({ applied: true, replayed: true, message: 'Applied.' }, replayed: true)
    [-> { client.strategies.rotate_webhook(ID, idempotency_key: 'rotate-1') },
     -> { client.with_response.strategies.rotate_webhook(ID, idempotency_key: 'rotate-1') }].each do |call|
      error = assert_raises(TradersPost::SecretNotReplayedError, &call)

      assert_kind_of TradersPost::ApiError, error
      assert_equal ['secret_not_replayed', 200, 'rotate-1', 'req_9'], [error.code, error.status, error.idempotency_key, error.request_id]
      assert_equal 'true', error.headers['Idempotent-Replayed']
      assert_equal '', error.body
      assert_includes error.message, 'The body is left out'
      refute_predicate error, :retryable?
      refute_predicate error, :outcome_unknown?
      assert_includes error.message, 'strategies.get_webhook'
    end
    assert_equal 2, calls.size
  end

  # A proxy may strip the header that marks a replay: the missing address is enough.
  def test_a_rotation_without_the_address_raises_without_the_replay_header
    client, = rotated({ applied: true, replayed: true }, replayed: false)
    error = assert_raises(TradersPost::SecretNotReplayedError) { client.strategies.rotate_webhook(ID) }

    assert_includes error.message, 'already rotated'
    refute_predicate error, :outcome_unknown?
  end

  def test_a_rotation_without_the_address_that_does_not_say_it_was_applied_does_not_claim_it
    [nil, {}, { url: nil }, { url: '' }, { applied: false }].each do |result|
      client, = rotated(result, replayed: false)

      assert_rotation_without_the_address(client, result.to_s, applied: false)
    end
    ['{"dry_run":false}', '{}'].each do |body|
      assert_rotation_without_the_address(answering(200, 'application/json', body), body, applied: false)
    end
  end

  def test_the_replay_header_alone_says_the_rotation_was_applied
    [nil, {}, { url: '' }].each do |result|
      client, = rotated(result, replayed: true)

      assert_rotation_without_the_address(client, result.to_s, applied: true)
    end
  end

  def assert_rotation_without_the_address(client, label, applied:)
    error = assert_raises(TradersPost::SecretNotReplayedError, label) { client.strategies.rotate_webhook(ID, idempotency_key: 'rotate-1') }

    assert_equal applied, error.message.include?('already rotated'), label
    assert_equal !applied, error.message.include?('had no webhook address'), label
    assert_includes error.message, 'strategies.get_webhook'
    assert_equal ['secret_not_replayed', 'rotate-1'], [error.code, error.idempotency_key], label
    refute_predicate error, :outcome_unknown?, label
    refute_predicate error, :retryable?, label
  end

  def test_a_webhook_rotation_that_answers_the_address_returns_it
    [false, true].each do |replayed|
      result = { webhook_id: 'wh_1', url: 'https://webhooks.example/secret' }
      result[:replayed] = true if replayed
      client, = rotated(result, replayed: replayed)

      assert_equal 'https://webhooks.example/secret', client.strategies.rotate_webhook(ID).url
    end
  end

  # The answers of these operations hold a webhook address or stream tickets: no error of a 2xx keeps them.
  SECRET_ANSWER_CALLS = {
    'the webhook of a strategy' => ->(client, options) { client.strategies.get_webhook(ID, request_options: options) },
    'a rotation' => ->(client, options) { client.strategies.rotate_webhook(ID, request_options: options) },
    'a streaming session' => ->(client, options) { client.streaming.open(request_options: options) }
  }.freeze

  def test_no_error_of_a_2xx_answer_with_a_secret_keeps_or_repeats_its_body
    body = '{"url":"https://webhooks.example/hunter2",}'
    SECRET_ANSWER_CALLS.each do |name, call|
      client = answering(200, 'application/json', body)
      raising = { on_response: ->(_) { raise 'callback broke' } }
      failures = [-> { call.(client, nil) }]
      failures << -> { call.(client, raising) } unless name == 'the webhook of a strategy'
      failures.each do |failure|
        error = assert_raises(TradersPost::Error, name, &failure)

        assert_equal '', error.body, name
        assert_includes error.message, 'The body is left out', name
        refute_includes error.full_message(highlight: false), 'hunter2', name
      end
    end
    unwritten = JSON.generate(dry_run: true, result: { url: 'https://webhooks.example/hunter2' }, preview: nil)
    error = assert_raises(TradersPost::DecodeError) { answering(200, 'application/json', unwritten).strategies.rotate_webhook(ID) }
    assert_equal '', error.body
    assert_includes error.message, 'The body is left out'
  end

  def test_an_error_status_of_an_operation_with_a_secret_keeps_its_body
    SECRET_ANSWER_CALLS.each do |name, call|
      error = assert_raises(TradersPost::ServerError, name) { call.(answering(502, 'application/json', '{"detail":"Upstream."}'), nil) }

      assert_equal '{"detail":"Upstream."}', error.body, name
    end
  end

  def test_a_callback_that_raises_after_a_write_keeps_the_body_of_an_answer_without_a_secret
    body = '{"dry_run":false,"result":{"applied":true}}'
    error = assert_raises(TradersPost::CallbackError) do
      answering(200, 'application/json', body).strategies.enable(ID, request_options: { on_response: ->(_) { raise 'callback broke' } })
    end

    assert_equal body, error.body
  end

  # Code of the caller runs inside a call (its `on_response:`, its `http_client:`) and may call the SDK itself.
  def test_a_call_made_inside_another_call_does_not_take_its_idempotency_key
    unexpected = stubbed(body: JSON.generate(dry_run: true, result: nil, preview: nil))
    inner = TradersPost::Client.new(TOKEN, http_client: unexpected)
    nested = [
      -> { assert_raises(TradersPost::DecodeError) { inner.strategies.enable(ID, idempotency_key: 'inner') } },
      -> { TradersPost::Client.new(TOKEN, http_client: stubbed).account.get }
    ]
    nested.each do |call|
      outer = TradersPost::Client.new(TOKEN, http_client: unexpected)
      error = assert_raises(TradersPost::DecodeError) do
        outer.strategies.enable(ID, idempotency_key: 'outer', request_options: { on_response: ->(_) { call.call } })
      end
      assert_equal 'outer', error.idempotency_key

      calling = lambda do |request|
        call.call
        unexpected.call(request)
      end
      error = assert_raises(TradersPost::DecodeError) { TradersPost::Client.new(TOKEN, http_client: calling).strategies.enable(ID, idempotency_key: 'outer') }
      assert_equal 'outer', error.idempotency_key
    end
  end

  # They are not sent (the token is what authenticates), so they are refused rather than dropped in silence.
  def test_a_user_and_password_in_the_base_url_are_refused_without_printing_them
    ['https://user:hunter2@api.example:8443/v', 'https://user@api.example', 'https://user:hunter2 x@api.example', 'https://user:hunter2@api.example:x'].each do |url|
      error = assert_raises(TradersPost::ConfigurationError, url) { TradersPost::Client.new(TOKEN, base_url: url) }

      refute_includes error.full_message(highlight: false), 'hunter2', url
      assert_nil error.cause
    end
  end

  def test_the_connect_timeout_is_below_the_total_timeout_of_the_client_and_of_one_call
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: stubbed(sent: sent))
    client.account.get
    client.account.get(request_options: { timeout: 0.5 })
    TradersPost::Client.new(TOKEN, timeout: 5, http_client: stubbed(sent: sent)).account.get

    assert_equal [10_000, 400, 4000], sent.map { |request| request.options[:connecttimeout_ms] }
  end

  # The webhook address accepts signals and a ticket opens a stream: neither belongs in a log.
  def test_a_model_prints_no_webhook_address_and_no_stream_ticket
    url = 'https://webhooks.example/trading/webhook/abc/secret-path'
    session = TradersPost::Client.new(TOKEN, http_client: stubbed(status: 201, body: JSON.generate(
      subprotocol: 'traderspost.v1', endpoints: { market: { url: 'wss://s.example/m', ticket: 'secret-ticket', expires_at: '2026-01-01T00:00:00Z' } }
    ))).streaming.open
    hook = TradersPost::Client.new(TOKEN, http_client: stubbed(body: JSON.generate(webhook_id: 'w1', url: url))).strategies.get_webhook(ID)

    require 'pp'
    [session, session.endpoints, session.endpoints.market, hook, [hook], { session: session }].each do |object|
      [object.to_s, object.inspect, object.pretty_inspect].each do |text|
        refute_includes text, 'secret-ticket'
        refute_includes text, 'secret-path'
      end
    end
    assert_includes session.endpoints.market.to_s, 'wss://s.example/m'
    assert_equal 'secret-ticket', session.endpoints.market.ticket
    assert_equal url, hook.to_h[:url]
    assert_includes hook.to_json, url
  end

  def test_the_token_is_read_from_the_environment
    previous = ENV.fetch('TRADERSPOST_TOKEN', nil)
    ENV['TRADERSPOST_TOKEN'] = TOKEN

    assert_equal 'Wage Capital', TradersPost::Client.new(base_url: BASE_URL).account.get.name
  ensure
    previous.nil? ? ENV.delete('TRADERSPOST_TOKEN') : ENV['TRADERSPOST_TOKEN'] = previous
  end

  def test_the_options_are_checked
    assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new(TOKEN, timeout: 0) }
    assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new(TOKEN, base_url: 'not a url') }
    assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new(TOKEN, http_client: 'nope') }
  end

  def test_the_client_does_not_print_the_token
    refute_includes TradersPost::Client.new('secret-token').inspect, 'secret-token'
  end

  def test_an_injected_http_client_sends_every_request
    sent = []
    http_client = lambda do |request|
      sent << request
      account_response
    end

    account = TradersPost::Client.new(TOKEN, http_client: http_client).account.get

    assert_equal 'Stubbed', account.name
    assert_equal 1, sent.length
    assert_equal 'https://api.traderspost.io/v1/account', sent.first.base_url
    assert_equal "Bearer #{TOKEN}", sent.first.options[:headers]['Authorization']
  end

  # The "Testing your code" example of the README: code that takes a client is tested without a network.
  def test_code_under_test_runs_against_a_stubbed_client
    strategy = Struct.new(:id, :name)
    page = Struct.new(:data)
    fake = Struct.new(:strategies).new(Struct.new(:list).new(page.new([strategy.new('s-1', 'Momentum')])))

    assert_equal(['s-1 Momentum'], fake.strategies.list.data.map { |s| "#{s.id} #{s.name}" })
  end

  def test_retryable_and_outcome_unknown_come_from_one_matrix
    answered = ->(code, **headers) { Typhoeus::Response.new(mock: true, code: code, headers: headers, body: '{}') }
    failed = ->(return_code) { Typhoeus::Response.new(mock: true, code: 0, return_code: return_code) }
    on_409 = ->(code) { Typhoeus::Response.new(mock: true, code: 409, body: JSON.generate(code: code)) }
    # ... with libcurl saying that no request began
    unsent = ->(return_code) { Typhoeus::Response.new(mock: true, code: 0, return_code: return_code, **NOT_SENT) }
    order = TradersPost::CreateOrderInput.new(symbol: 'AAPL')
    reads = ->(client) { client.account.get }
    writes = ->(client) { client.strategies.enable(ID) }
    previews = ->(client) { client.strategies.preview_enable(ID) }
    orders = ->(client) { client.orders.create('acct', order) }
    # label => [call, answer, retryable, outcome_unknown]
    cases = {
      'read 429' => [reads, answered.call(429), true, false],
      'read 502' => [reads, answered.call(502), true, false],
      'read 503' => [reads, answered.call(503), true, false],
      'read 504' => [reads, answered.call(504), true, false],
      'read 404' => [reads, answered.call(404), false, false],
      'read 408' => [reads, answered.call(408), false, false],
      'read 500' => [reads, answered.call(500), false, false],
      'read timeout' => [reads, failed.call(:operation_timedout), true, false],
      'read reset' => [reads, failed.call(:recv_error), true, false],
      'read connect failure' => [reads, failed.call(:couldnt_connect), true, false],
      'write 429' => [writes, answered.call(429), true, false],
      'write 502' => [writes, answered.call(502), false, true],
      'write 503' => [writes, answered.call(503), false, true],
      'write 503 with Retry-After' => [writes, answered.call(503, 'Retry-After' => '1'), true, false],
      'write 503 with Retry-After and the key kept' => [writes, answered.call(503, 'Retry-After' => '1', 'Idempotency-Key-Kept' => 'true'), false, true],
      'write 504' => [writes, answered.call(504), false, true],
      'write 408' => [writes, answered.call(408), false, true],
      'write 404' => [writes, answered.call(404), false, false],
      'write 422' => [writes, answered.call(422), false, false],
      'write 409 without a code' => [writes, answered.call(409), false, true],
      'write 409 with a code' => [writes, on_409.call('conflict'), false, false],
      'write 409 in progress' => [writes, on_409.call('idempotency_in_progress'), false, true],
      'write 500' => [writes, answered.call(500), false, false],
      'write 500 with the key kept' => [writes, answered.call(500, 'Idempotency-Key-Kept' => 'true'), false, true],
      'write timeout' => [writes, failed.call(:operation_timedout), false, true],
      'write reset' => [writes, failed.call(:recv_error), false, true],
      'write connect failure before sending' => [writes, unsent.call(:couldnt_connect), true, false],
      'write DNS failure before sending' => [writes, unsent.call(:couldnt_resolve_host), true, false],
      'preview 502' => [previews, answered.call(502), false, false],
      'order 500' => [orders, answered.call(500), false, true],
      'order 503 bare' => [orders, answered.call(503), false, true],
      'order 504' => [orders, answered.call(504), false, true],
      'order 408' => [orders, answered.call(408), false, true],
      'order 404' => [orders, answered.call(404), false, false],
      'order 422' => [orders, answered.call(422), false, false],
      'order 429' => [orders, answered.call(429), true, false],
      'order 503 with Retry-After' => [orders, answered.call(503, 'Retry-After' => '1'), false, true],
      'order 502' => [orders, answered.call(502), false, true],
      'order timeout' => [orders, failed.call(:operation_timedout), false, true],
      'order reset' => [orders, failed.call(:recv_error), false, true],
      'order connect failure before sending' => [orders, unsent.call(:couldnt_connect), true, false]
    }

    cases.each do |label, (call, answer, retryable, unknown)|
      client = on_the_wire(answer)
      error = assert_raises(TradersPost::Error, label) { call.call(client) }

      assert_equal retryable, error.retryable?, "#{label}: retryable?"
      assert_equal unknown, error.outcome_unknown?, "#{label}: outcome_unknown?"
      refute error.retryable? && error.outcome_unknown?, "#{label}: never both"
    end
  end

  # The pinned rule of every SDK (sdks/README.md "outcome_unknown"), in the five cases that tell the SDKs apart.
  def test_outcome_unknown_is_true_only_for_a_write_that_may_have_been_applied
    answer = ->(code, **headers) { Typhoeus::Response.new(mock: true, code: code, headers: headers, body: '{}') }
    order = TradersPost::CreateOrderInput.new(symbol: 'AAPL')
    flags = lambda do |response, &call|
      error = assert_raises(TradersPost::ServerError) { call.call(TradersPost::Client.new(TOKEN, http_client: ->(_) { response })) }
      [error.retryable?, error.outcome_unknown?]
    end

    assert_equal [false, true], flags.call(answer.call(500)) { |c| c.orders.create('acct', order) }, 'a plain 500 on an order write'
    assert_equal [false, false], flags.call(answer.call(500)) { |c| c.strategies.enable(ID) }, 'a plain 500 on another write'
    assert_equal [false, true], flags.call(answer.call(503)) { |c| c.strategies.enable(ID) }, 'a bare 503 on a write'
    assert_equal [true, false], flags.call(answer.call(503, 'Retry-After' => '1')) { |c| c.strategies.enable(ID) }, '503 with Retry-After on another write'
    [500, 502, 503, 504].each { |code| assert_equal false, flags.call(answer.call(code)) { |c| c.account.get }.last, "a read after #{code} is never unknown" }
  end

  def test_a_400_is_a_bad_request_error_and_a_422_a_validation_error
    body = JSON.generate(status: 400, code: 'bad_request', title: 'Bad Request', detail: 'The cursor is not valid.')
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 400, body: body, headers: { 'Content-Type' => 'application/problem+json' }) }
    error = assert_raises(TradersPost::BadRequestError) { TradersPost::Client.new(TOKEN, http_client: http_client).strategies.list }

    assert_equal 400, error.status
    assert_equal 'bad_request', error.code
    assert_equal 'The cursor is not valid.', error.message
    refute_kind_of TradersPost::ValidationError, error
    refute_predicate error, :retryable?
    refute_predicate error, :outcome_unknown?
  end

  # The set that every SDK holds to the stricter rule: place, modify and cancel an order, cancel all orders, close a position, close all.
  def test_the_six_order_and_position_writes_are_the_calls_at_a_broker_and_no_other_call_is
    order = TradersPost::CreateOrderInput.new(symbol: 'AAPL')
    # label => [call, at a broker, a write]
    calls = {
      'order create' => [->(client) { client.orders.create('acct', order) }, true, true],
      'order modify' => [->(client) { client.orders.modify('acct', 'ord-1') }, true, true],
      'order cancel' => [->(client) { client.orders.cancel('acct', 'ord-1') }, true, true],
      'cancel all orders' => [->(client) { client.orders.cancel_all('acct') }, true, true],
      'position close' => [->(client) { client.positions.close('acct', 'AAPL') }, true, true],
      'close all positions' => [->(client) { client.positions.close_all('acct') }, true, true],
      'preview of an order' => [->(client) { client.orders.preview_create('acct', order) }, false, false],
      'another write' => [->(client) { client.strategies.enable(ID) }, false, true],
      'order read' => [->(client) { client.orders.get('acct', 'ord-1') }, false, false],
      'orders list' => [->(client) { client.orders.list('acct') }, false, false],
      'positions read' => [->(client) { client.positions.get('acct', 'AAPL') }, false, false]
    }
    answers = { '500' => [500, {}], '502' => [502, {}], '503' => [503, {}], '503 with Retry-After' => [503, { 'Retry-After' => '1' }],
                '504' => [504, {}], '408' => [408, {}] }

    answers.each do |name, (code, headers)|
      answer = Typhoeus::Response.new(mock: true, code: code, headers: headers, body: '{}')

      calls.each do |label, (call, at_broker, write)|
        error = assert_raises(TradersPost::Error, "#{label} #{name}") { call.call(TradersPost::Client.new(TOKEN, http_client: ->(_request) { answer })) }

        if at_broker
          assert_equal [false, true], [error.retryable?, error.outcome_unknown?], "#{label} #{name}"
        elsif !write
          refute error.outcome_unknown?, "#{label} #{name}"
        elsif name == '500'
          refute error.outcome_unknown?, "#{label} #{name}"
        elsif name == '503 with Retry-After'
          assert_equal [true, false], [error.retryable?, error.outcome_unknown?], "#{label} #{name}"
        end
      end
    end
  end

  def test_the_error_classes_follow_the_one_hierarchy
    {
      400 => TradersPost::BadRequestError, 401 => TradersPost::AuthenticationError, 402 => TradersPost::PaymentRequiredError,
      403 => TradersPost::PermissionError, 404 => TradersPost::NotFoundError, 409 => TradersPost::ConflictError, 422 => TradersPost::ValidationError,
      429 => TradersPost::RateLimitError, 500 => TradersPost::ServerError, 502 => TradersPost::ServerError,
      405 => TradersPost::ApiError, 410 => TradersPost::ApiError, 413 => TradersPost::ApiError
    }.each do |status, klass|
      http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: status, body: '{}') }
      error = assert_raises(TradersPost::ApiError, status.to_s) { TradersPost::Client.new(TOKEN, http_client: http_client).account.get }

      assert_instance_of klass, error, status.to_s
      assert_equal status, error.status
    end
    assert_operator TradersPost::ApiError, :<, TradersPost::Error
    [TradersPost::ConnectionError, TradersPost::TimeoutError, TradersPost::ConfigurationError, TradersPost::InvalidArgumentError].each do |klass|
      assert_operator klass, :<, TradersPost::Error
      refute_operator klass, :<, TradersPost::ApiError
    end
    refute_operator TradersPost::TimeoutError, :<, TradersPost::ConnectionError
    refute_operator TradersPost::ValidationError, :<, TradersPost::BadRequestError
    refute_operator TradersPost::BadRequestError, :<, TradersPost::ValidationError
  end

  def test_a_connection_failure_keeps_its_cause_and_a_403_its_required_scopes
    refused = ->(_request) { Typhoeus::Response.new(mock: true, code: 0, return_code: :couldnt_connect, return_message: 'Failed to connect') }
    error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, http_client: refused).account.get }

    assert_equal :couldnt_connect, error.return_code
    assert_kind_of StandardError, error.cause
    assert_includes error.cause.message, 'connect'

    timed_out = ->(_request) { Typhoeus::Response.new(mock: true, code: 0, return_code: :operation_timedout) }
    assert_kind_of StandardError, assert_raises(TradersPost::TimeoutError) { TradersPost::Client.new(TOKEN, http_client: timed_out).account.get }.cause

    body = JSON.generate(status: 403, code: 'insufficient_scope', title: 'Forbidden', required_scopes: ['write:trading:live'])
    forbidden = ->(_request) { Typhoeus::Response.new(mock: true, code: 403, body: body) }
    denied = assert_raises(TradersPost::PermissionError) { TradersPost::Client.new(TOKEN, http_client: forbidden).account.get }

    assert_equal ['write:trading:live'], denied.required_scopes
  end

  # --- per-call options ---

  def stalling_server
    server = TCPServer.new('127.0.0.1', 0)
    acceptor = Thread.new do
      loop do
        Thread.new(server.accept) do |socket|
          read_request(socket)
          socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{\"id\":")
          sleep 5
          socket.close
        rescue IOError, SystemCallError
          nil
        end
      end
    rescue IOError
      nil
    end
    yield "http://127.0.0.1:#{server.addr[1]}"
  ensure
    acceptor&.kill
    server&.close
  end

  def test_a_per_call_timeout_covers_the_body_and_beats_the_client_default
    stalling_server do |base_url|
      client = TradersPost::Client.new(TOKEN, base_url: base_url, timeout: 30)
      started = Time.now

      assert_raises(TradersPost::TimeoutError) { client.account.get(request_options: { timeout: 0.15 }) }
      assert_raises(TradersPost::TimeoutError) { client.strategies.enable(ID, request_options: TradersPost::RequestOptions.new(timeout: 0.15)) }
      assert_operator Time.now - started, :<, 3, 'the client default of 30 s did not apply'
    end
  end

  def test_per_call_headers_are_sent
    sent = []
    http_client = ->(request) { sent << request && account_response }
    TradersPost::Client.new(TOKEN, http_client: http_client).account.get(request_options: { headers: { 'X-Trace-Id' => 'trace-1' } })
    headers = sent.first.options[:headers]

    assert_equal 'trace-1', headers['X-Trace-Id']
    assert_equal "Bearer #{TOKEN}", headers['Authorization']
    assert_equal 'application/json', headers['Accept']
  end

  def test_a_per_call_header_the_gem_owns_is_refused_before_anything_is_sent
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: ->(request) { sent << request && account_response })

    ['Authorization', 'authorization', 'User-Agent', 'user-agent', 'Accept', 'content-type', 'Content-Type', 'Idempotency-Key', :'idempotency-key'].each do |name|
      error = assert_raises(TradersPost::InvalidArgumentError, name.to_s) { client.account.get(request_options: { headers: { 'X-Trace-Id' => 'ok', name => 'x' } }) }
      assert_includes error.message, name.to_s
      assert_raises(TradersPost::InvalidArgumentError, name.to_s) { client.strategies.enable(ID, request_options: { headers: { name => 'x' } }) }
    end
    assert_empty sent
  end

  # A line break makes the HTTP library fail the request after the call was counted as sent, and other bytes would go out as they are.
  def test_an_idempotency_key_or_a_header_that_is_not_printable_ascii_is_refused_before_anything_is_sent
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: stubbed(sent: sent))
    calls = lambda do |bad|
      [-> { client.orders.cancel(ID, ID, idempotency_key: bad) }, -> { client.orders.cancel_all(ID, idempotency_key: bad) },
       -> { client.positions.close_all(ID, request_options: { idempotency_key: bad }) }, -> { client.strategies.enable(ID, idempotency_key: bad) },
       -> { client.strategies.enable(ID, request_options: { headers: { 'X-Trace-Id' => bad } }) },
       -> { client.account.get(request_options: { headers: { 'X-Trace-Id' => bad } }) },
       -> { client.account.get(request_options: { headers: { bad => 'x' } }) }]
    end

    ["key\r\nX-Injected: 1", "key\n", "key\u00e9", "key\x00", "\xff".dup.force_encoding(Encoding::UTF_8)].each do |bad|
      calls.call(bad).each do |call|
        error = assert_raises(TradersPost::InvalidArgumentError, bad.inspect, &call)
        refute_predicate error, :outcome_unknown?, bad.inspect
        refute_includes error.message, 'X-Injected'
      end
    end
    assert_empty sent
  end

  def test_the_mock_sees_the_per_call_header
    client(TOKEN).account.get(request_options: { headers: { 'X-Trace-Id' => 'trace-7' } })

    assert_equal 'trace-7', mock('/__requests').last['headers']['x-trace-id']
  end

  def test_on_response_receives_the_final_answer_of_a_success_and_of_an_error_but_not_of_a_failure_without_one
    seen = []
    callback = ->(info) { seen << info }
    ok = ->(_request) { Typhoeus::Response.new(mock: true, code: 200, headers: { 'Content-Type' => 'application/json', 'X-Request-Id' => 'req-1' }, body: account_response.body) }
    TradersPost::Client.new(TOKEN, http_client: ok).account.get(request_options: { on_response: callback })

    refused = ->(_request) { Typhoeus::Response.new(mock: true, code: 429, headers: { 'Retry-After' => '3', 'X-Request-Id' => 'req-2' }, body: '{}') }
    assert_raises(TradersPost::RateLimitError) { TradersPost::Client.new(TOKEN, http_client: refused).account.get(request_options: { on_response: callback }) }

    down = ->(_request) { Typhoeus::Response.new(mock: true, code: 0, return_code: :couldnt_connect) }
    assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, http_client: down).account.get(request_options: { on_response: callback }) }

    assert_equal [200, 429], seen.map(&:status)
    assert_equal %w[req-1 req-2], seen.map(&:request_id)
    assert_equal 3.0, seen.last.retry_after
    assert_equal 'application/json', seen.first.headers['Content-Type']
  end

  def test_the_idempotency_key_option_sets_a_write_key_and_a_read_refuses_it
    sent = []
    http_client = ->(request) { sent << request && Typhoeus::Response.new(mock: true, code: 200, body: JSON.generate(dry_run: false, result: { id: ID, enabled: true, changed: false }, preview: nil), headers: { 'Content-Type' => 'application/json' }) }
    client = TradersPost::Client.new(TOKEN, http_client: http_client)
    client.strategies.enable(ID, request_options: { idempotency_key: 'from-options' })

    assert_equal 'from-options', sent.first.options[:headers][:'Idempotency-Key']

    sent.clear
    assert_raises(TradersPost::InvalidArgumentError) { client.account.get(request_options: { idempotency_key: 'on-a-read' }) }
    assert_empty sent
  end

  def test_a_preview_cannot_be_sent_with_an_idempotency_key
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: ->(request) { sent << request && account_response })

    assert_raises(TradersPost::InvalidArgumentError) { client.strategies.preview_enable(ID, request_options: { idempotency_key: 'on-a-preview' }) }
    assert_raises(TradersPost::InvalidArgumentError) { client.strategies.preview_enable(ID, idempotency_key: 'on-a-preview') }
    assert_raises(TradersPost::InvalidArgumentError) { client.orders.preview_create('acct', TradersPost::CreateOrderInput.new(symbol: 'AAPL'), request_options: { idempotency_key: 'k' }) }
    assert_empty sent
  end

  def test_the_path_of_the_base_url_is_a_prefix_of_every_path_and_a_trailing_slash_adds_no_second_slash
    sent = []
    http_client = ->(request) { sent << request && account_response }
    ['https://proxy.example/tp', 'https://proxy.example/tp/', 'https://proxy.example'].each do |base_url|
      TradersPost::Client.new(TOKEN, base_url: base_url, http_client: http_client).account.get
    end

    assert_equal %w[https://proxy.example/tp/v1/account https://proxy.example/tp/v1/account https://proxy.example/v1/account], sent.map(&:base_url)
  end

  def test_unknown_or_malformed_request_options_are_refused_before_sending
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: ->(request) { sent << request && account_response })

    [{ max_retries: 2 }, { timeout: 0 }, { timeout: 'soon' }, { headers: 'X: y' }, { on_response: 1 }, 'timeout'].each do |bad|
      assert_raises(TradersPost::InvalidArgumentError, bad.inspect) { client.account.get(request_options: bad) }
    end
    assert_empty sent
  end

  def test_request_options_work_with_with_response_and_the_list_all_twin
    sent = []
    http_client = lambda do |request|
      sent << request
      Typhoeus::Response.new(mock: true, code: 200, body: JSON.generate(data: [], pagination: { limit: 25, has_more: false, next_cursor: nil }), headers: { 'Content-Type' => 'application/json' })
    end
    client = TradersPost::Client.new(TOKEN, http_client: http_client)
    client.with_response.strategies.list(request_options: { headers: { 'X-A' => '1' } })
    client.strategies.list_all(request_options: { headers: { 'X-A' => '2' } }).to_a

    assert_equal %w[1 2], sent.map { |request| request.options[:headers]['X-A'] }
  end

  # --- ids ---

  def test_a_models_id_goes_back_as_it_is_whatever_its_shape
    ['ibkr-9981', '1234567890123456789', 'ORD.2026/12'].each do |id|
      order = TradersPost::Order.build_from_hash(id: id, symbol: 'AAPL')
      sent = []
      http_client = ->(request) { sent << request && account_response }
      TradersPost::Client.new(TOKEN, http_client: http_client).orders.get(ID, order.id) rescue nil # the answer is not an order: only the request is looked at

      assert_includes sent.first.base_url, "/orders/#{ERB::Util.url_encode(id)}", id
      assert_instance_of String, order.id
    end
  end

  # --- unknown enum values ---

  def test_an_enum_value_the_sdk_does_not_know_keeps_its_raw_value_and_goes_back_unchanged
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 200, headers: { 'Content-Type' => 'application/json' }, body: JSON.generate(id: ID, name: 'x', status: 'brand_new_status', timezone: 'UTC', is_active: true)) }
    account = TradersPost::Client.new(TOKEN, http_client: http_client).account.get

    assert_equal 'brand_new_status', account.status
    assert_equal 'brand_new_status', JSON.parse(account.to_json)['status']
    assert_equal 'brand_new_status', account.to_h['status'] || account.to_h[:status]

    sent = []
    capture = ->(request) { sent << request && Typhoeus::Response.new(mock: true, code: 500, body: '{}') }
    input = TradersPost::CreateOrderInput.new(symbol: 'AAPL', side: 'buy_to_cover_later', order_type: 'iceberg')
    assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: capture).orders.create(ID, input) }

    body = JSON.parse(sent.first.options[:body])
    assert_equal 'buy_to_cover_later', body['side']
    assert_equal 'iceberg', body['order_type']
  end

  # --- decimals ---

  def order_body(**fields)
    sent = []
    http_client = ->(request) { sent << request && Typhoeus::Response.new(mock: true, code: 500, body: '{}') }
    input = TradersPost::CreateOrderInput.new(symbol: 'AAPL', side: 'buy', **fields)
    assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client).orders.create(ID, input) }
    [JSON.parse(sent.first.options[:body]), input]
  end

  def test_decimal_inputs_take_a_big_decimal_or_an_integer_and_are_sent_as_the_exact_plain_string
    body, input = order_body(quantity: BigDecimal('0.1') + BigDecimal('0.2'), limit_price: BigDecimal('1e30'), stop_price: BigDecimal('1e-30'), notional: 5, trail_amount: BigDecimal('-0'),
                             trail_percent: '1.50')

    assert_equal '0.3', body['quantity']
    assert_equal '1000000000000000000000000000000', body['limit_price']
    assert_equal '0.000000000000000000000000000001', body['stop_price']
    assert_equal '5', body['notional']
    assert_equal '0', body['trail_amount']
    assert_equal '1.50', body['trail_percent'], 'a String goes as it is'
    assert_kind_of BigDecimal, input.quantity, 'the caller\'s model is not changed'
  end

  def test_decimal_inputs_inside_a_leg_are_converted_too
    leg = TradersPost::StopLossLegInput.new(stop_price: BigDecimal('99.95'))
    body, = order_body(quantity: 1, order_class: 'oto', stop_loss: leg)

    assert_equal '99.95', body['stop_loss']['stop_price']
  end

  def test_a_float_or_a_non_finite_decimal_is_refused_before_sending
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: ->(request) { sent << request && account_response })
    [0.1, BigDecimal('NaN'), BigDecimal('Infinity')].each do |bad|
      assert_raises(TradersPost::InvalidArgumentError, bad.inspect) { client.orders.create(ID, TradersPost::CreateOrderInput.new(symbol: 'AAPL', side: 'buy', quantity: bad)) }
    end
    assert_empty sent
  end

  def with_environment(values)
    previous = values.keys.to_h { |name| [name, ENV.fetch(name, nil)] }
    values.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
    yield
  ensure
    previous.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  def test_from_env_reads_the_three_variables_and_the_plain_constructor_ignores_two_of_them
    with_environment('TRADERSPOST_TOKEN' => 'env-token', 'TRADERSPOST_BASE_URL' => 'http://127.0.0.1:1', 'TRADERSPOST_GATEWAY_URL' => 'wss://gw.internal:9443') do
      sent = []
      http_client = ->(request) { sent << request && account_response }
      client = TradersPost::Client.from_env(http_client: http_client)
      client.account.get

      assert_equal 'http://127.0.0.1:1/v1/account', sent.first.base_url
      assert_equal 'Bearer env-token', sent.first.options[:headers]['Authorization']
      assert_equal 'wss://gw.internal:9443', client.stream(market: %w[AAPL]).gateway_url

      plain = TradersPost::Client.new(http_client: http_client)
      plain.account.get

      assert_equal 'https://api.traderspost.io/v1/account', sent.last.base_url
      assert_nil plain.stream(market: %w[AAPL]).gateway_url
    end
  end

  def test_from_env_prefers_an_argument_and_treats_an_empty_variable_as_unset
    with_environment('TRADERSPOST_TOKEN' => 'env-token', 'TRADERSPOST_BASE_URL' => '', 'TRADERSPOST_GATEWAY_URL' => 'wss://gw.internal') do
      sent = []
      http_client = ->(request) { sent << request && account_response }
      client = TradersPost::Client.from_env(token: 'arg-token', gateway_url: 'ws://arg.internal', http_client: http_client)
      client.account.get

      assert_equal 'https://api.traderspost.io/v1/account', sent.first.base_url
      assert_equal 'Bearer arg-token', sent.first.options[:headers]['Authorization']
      assert_equal 'ws://arg.internal', client.stream(market: %w[AAPL]).gateway_url
    end
  end

  def test_an_error_that_did_not_come_from_an_answer_is_not_retryable
    refute_predicate TradersPost::Error.new('x'), :retryable?
    refute_predicate TradersPost::ValidationError.new('x'), :retryable?
    refute_predicate TradersPost::ConnectionError.new('x'), :retryable?
  end

  def test_a_body_that_stalls_is_cut_by_the_timeout_and_a_write_is_not_repeated
    hits = Queue.new
    server = TCPServer.new('127.0.0.1', 0)
    acceptor = Thread.new do
      loop do
        socket = server.accept
        hits << 1
        Thread.new(socket) do |client|
          read_request(client)
          client.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 100\r\n\r\n{\"id\":")
          sleep 5
          client.close
        rescue IOError, SystemCallError
          nil
        end
      end
    rescue IOError
      nil
    end
    base_url = "http://127.0.0.1:#{server.addr[1]}"
    started = Time.now

    write = assert_raises(TradersPost::TimeoutError) { TradersPost::Client.new(TOKEN, base_url: base_url, timeout: 0.15).strategies.enable(ID) }

    assert_operator Time.now - started, :<, 2, 'the timeout is total: a stalled body does not hold the call'
    assert_equal 1, hits.size, 'a write whose outcome is unknown is not repeated'
    refute_predicate write, :retryable?
    refute_nil write.idempotency_key

    read = assert_raises(TradersPost::TimeoutError) { TradersPost::Client.new(TOKEN, base_url: base_url, timeout: 0.15).account.get }

    assert_predicate read, :retryable?
    assert_equal 2, hits.size, 'the gem sends each call once, a read too'
  ensure
    acceptor&.kill
    server&.close
  end

  ACCOUNT_BODY = '{"id":"9a4c2e17-3d58-4b60-a1f9-7c0e5d8b3a26","name":"Wage Capital","is_active":true,"timezone":"America/New_York"}'

  def stubbed(status: 200, body: ACCOUNT_BODY, sent: [])
    lambda do |request|
      sent << request
      Typhoeus::Response.new(mock: true, code: status, body: body, headers: { 'Content-Type' => 'application/json' })
    end
  end

  def without_env_token
    before = ENV.delete('TRADERSPOST_TOKEN')
    yield
  ensure
    ENV['TRADERSPOST_TOKEN'] = before unless before.nil?
  end

  def test_the_token_provider_is_called_before_every_request_and_nothing_is_cached
    sent = []
    calls = 0
    client = TradersPost::Client.new(token_provider: -> { "access-#{calls += 1}" }, http_client: stubbed(sent: sent))

    assert_equal 0, calls
    2.times { client.account.get }
    assert_equal(['Bearer access-1', 'Bearer access-2'], sent.map { |request| request.options[:headers]['Authorization'] })
  end

  # Every model: a nil given for a nullable list or map is a value (it clears the setting), as for any other nullable member.
  # A caller reads a problem from its own `JSON.parse`, with string keys, also one written again by `to_hash` or `to_json`.
  def test_the_errors_of_a_problem_are_read_from_string_keys
    entries = [
      { 'field' => 'name', 'message' => 'Too long.' },
      { 'code' => 'invalid-ticker', 'title' => 'Invalid ticker', 'description' => nil },
      { 'field' => 'name', 'message' => 'Too long.', 'hint' => 'new in a later version' },
      { 'code' => 'invalid-ticker', 'title' => nil, 'description' => 'Unknown.', 'severity' => 'high' }
    ]
    body = { 'type' => 'about:blank', 'title' => 'Refused.', 'status' => 422, 'code' => 'validation_failed', 'errors' => entries }
    given = Marshal.load(Marshal.dump(body))

    problem = TradersPost::Problem.build_from_hash(body)

    assert_equal given, body, 'the hash of the caller was changed'
    [problem, TradersPost::Problem.build_from_hash(JSON.parse(problem.to_json)), TradersPost::Problem.build_from_hash(problem.to_hash)].each do |read|
      assert_equal [TradersPost::FieldError, TradersPost::SignalError] * 2, read.errors.map(&:class)
      assert_equal ['Too long.', 'Invalid ticker', 'Too long.', nil], read.errors.map { |e| e.respond_to?(:message) ? e.message : e.title }
    end
  end

  # An answer with a member added in a later version of the API is still read, as the kind its known members make it.
  def test_an_outcome_with_an_unknown_member_is_read_as_the_kind_it_is
    written = { 'dry_run' => false, 'result' => { 'applied' => true }, 'preview' => nil, 'added_later' => 1 }
    preview = { 'dry_run' => true, 'result' => nil, 'preview' => {}, 'added_later' => 1 }

    assert_equal false, TradersPost.const_get(:StrategiesEnableOutcome).build(written).dry_run
    assert_equal true, TradersPost.const_get(:StrategiesEnableOutcome).build(preview).dry_run
    assert_nil TradersPost.const_get(:StrategiesEnableOutcome).build({ 'nothing_known' => 1 })
  end

  def test_a_nil_of_a_nullable_list_or_map_is_kept
    checked = []
    TradersPost.constants.map { |name| TradersPost.const_get(name) }.grep(Class).select { |kind| kind.respond_to?(:acceptable_openapi_nullable) }.each do |model|
      model.openapi_types.each do |name, type|
        next unless type.to_s.start_with?('Array<', 'Hash<') && model.acceptable_openapi_nullable.include?(name)

        value = model.new(name => nil)
        assert value.to_h.key?(model.acceptable_attribute_map[name]), "#{model}##{name}"
        checked << "#{model}##{name}"
      end
    end
    assert_includes checked, 'TradersPost::UpdateStrategyInput#trading_windows'
  end

  def test_a_nil_member_of_an_order_is_sent_like_one_left_out_and_a_setting_keeps_its_nil
    bodies = []
    http = lambda do |request|
      bodies << request.options[:body].to_s
      Typhoeus::Response.new(mock: true, code: 500, body: '{}', headers: { 'Content-Type' => 'application/json' })
    end
    client = TradersPost::Client.new('t', http_client: http)
    left = { symbol: 'AAPL', side: 'buy', order_type: 'market', quantity: '1' }
    calls = [
      -> { client.orders.create('acct', TradersPost::CreateOrderInput.new(left)) },
      -> { client.orders.create('acct', TradersPost::CreateOrderInput.new(left.merge(limit_price: nil))) },
      -> { client.orders.modify('acct', 'ord', TradersPost::ModifyOrderInput.new(stop_price: nil)) },
      -> { client.strategies.update('st', TradersPost::UpdateStrategyInput.new(quantity: nil)) },
    ]
    calls.each { |call| assert_raises(TradersPost::ServerError) { call.call } }

    assert_equal bodies[0], bodies[1]
    refute_includes bodies[2], 'stop_price'
    assert_includes bodies[3], '"quantity":null'
  end

  def test_a_token_and_a_provider_are_refused_and_so_is_neither
    without_env_token do
      assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new('t', token_provider: -> { 'p' }) }
      assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new }
      assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new(token_provider: 'not callable') }
    end
  end

  def test_a_provider_wins_over_the_environment
    sent = []
    before = ENV['TRADERSPOST_TOKEN']
    ENV['TRADERSPOST_TOKEN'] = 'from-env'
    TradersPost::Client.new(token_provider: -> { 'provided' }, http_client: stubbed(sent: sent)).account.get
    TradersPost::Client.from_env(token_provider: -> { 'provided' }, http_client: stubbed(sent: sent)).account.get

    assert_equal(['Bearer provided'] * 2, sent.map { |request| request.options[:headers]['Authorization'] })
  ensure
    ENV['TRADERSPOST_TOKEN'] = before
  end

  def test_a_provider_failure_sends_nothing_and_is_never_unknown
    order = TradersPost::CreateOrderInput.new(symbol: 'AAPL', side: 'buy', order_type: 'market', quantity: '1')
    [-> { raise 'the refresh failed' }, -> { '' }, -> {}, -> { "SECRET\r\nX: 1" }].each do |provider|
      sent = []
      client = TradersPost::Client.new(token_provider: provider, http_client: stubbed(sent: sent))
      error = assert_raises(TradersPost::TokenProviderError) { client.orders.create(ID, order) }

      assert_kind_of TradersPost::ConfigurationError, error
      refute error.outcome_unknown?
      refute_includes error.message, 'SECRET'
      assert_empty sent
    end
  end

  def test_nothing_printed_shows_the_token
    client = TradersPost::Client.new('SECRET-token')

    [client, client.orders, client.streaming, client.with_response].each { |object| refute_includes object.inspect, 'SECRET' }
  end

  def test_an_answer_that_says_unknown_is_believed_on_any_status_of_a_write_and_never_of_a_preview
    [400, 409, 422, 429, 500, 503].each do |status|
      client = TradersPost::Client.new(TOKEN, http_client: stubbed(status: status, body: '{"outcome_unknown":true}'))
      error = assert_raises(TradersPost::ApiError) { client.strategies.enable(ID) }

      assert error.outcome_unknown?, status.to_s
      refute error.retryable?, status.to_s
      preview = assert_raises(TradersPost::ApiError) { client.strategies.preview_enable(ID) }
      refute preview.outcome_unknown?, status.to_s
      read = assert_raises(TradersPost::ApiError) { client.account.get }
      refute read.outcome_unknown?, status.to_s
    end
  end

  def test_an_empty_path_id_is_refused_before_anything_is_sent
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: stubbed(sent: sent))

    [-> { client.orders.get(ID, '') }, -> { client.orders.cancel(ID, '') }, -> { client.orders.cancel_all('') }].each do |call|
      assert_includes assert_raises(TradersPost::InvalidArgumentError, &call).message, 'empty'
    end
    assert_empty sent
  end

  def test_a_nil_path_id_is_refused_before_anything_is_sent
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: stubbed(sent: sent))

    [-> { client.orders.get(ID, nil) }, -> { client.orders.cancel(nil, ID) }, -> { client.orders.cancel_all(nil) }].each do |call|
      assert_raises(TradersPost::InvalidArgumentError, &call)
    end
    assert_empty sent
  end

  def test_an_empty_or_dot_path_id_is_refused_before_anything_is_sent
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: stubbed(sent: sent))

    ['', '.', '..'].each do |id|
      assert_raises(TradersPost::InvalidArgumentError, id.inspect) { client.orders.cancel(ID, id) }
    end
    assert_empty sent
  end

  def test_modify_takes_the_input_as_create_does_or_as_body
    sent = []
    client = TradersPost::Client.new(TOKEN, http_client: stubbed(status: 422, body: '{}', sent: sent))
    input = TradersPost::ModifyOrderInput.new(limit_price: '21005')

    assert_raises(TradersPost::ValidationError) { client.orders.modify(ID, ID, input) }
    assert_raises(TradersPost::ValidationError) { client.orders.modify(ID, ID, body: input) }
    assert_raises(TradersPost::ValidationError) { client.orders.preview_modify(ID, ID, input) }
    assert_equal(['{"limit_price":"21005"}'] * 3, sent.map { |request| request.options[:body] })
    assert_raises(TradersPost::InvalidArgumentError) { client.orders.modify(ID, ID, input, body: input) }
    assert_equal 3, sent.size
  end

  def test_a_method_shows_its_real_parameters
    parameters = TradersPost::Client.new(TOKEN).orders.method(:modify).parameters

    assert_equal %i[id order_id input idempotency_key body request_options], parameters.reject { |type, _| type == :keyrest }.map(&:last)
  end

  def test_a_model_writes_its_times_as_rfc_3339_in_json
    order = TradersPost::Order.build_from_hash(id: ID, created_at: '2026-12-22T05:35:28.125Z', filled_at: '2026-12-22T05:35:28Z')
    json = JSON.parse(order.to_json)

    assert_equal '2026-12-22T05:35:28.125000Z', json['created_at']
    assert_equal '2026-12-22T05:35:28Z', json['filled_at']
    assert_equal json, JSON.parse(JSON.generate([order])).first
    assert_instance_of Time, order.to_h[:created_at]
  end

  def test_an_empty_ca_file_is_unset_and_a_missing_one_is_refused
    TradersPost::Client.new(TOKEN, ca_file: '')
    TradersPost::OAuth.new(ca_file: '')

    assert_raises(TradersPost::ConfigurationError) { TradersPost::Client.new(TOKEN, ca_file: '/no/such/ca.pem') }
    assert_raises(TradersPost::ConfigurationError) { TradersPost::OAuth.new(ca_file: '/no/such/ca.pem') }
  end

  private

  # One request answered on a TLS socket whose certificate is signed by a throwaway CA, the way a private CA is used.
  def with_tls_server
    ca_key = OpenSSL::PKey::RSA.new(2048)
    ca = certificate('CN=test-ca', ca_key, nil, ca_key, ca: true)
    key = OpenSSL::PKey::RSA.new(2048)
    cert = certificate('CN=127.0.0.1', key, ca, ca_key, san: 'IP:127.0.0.1')
    context = OpenSSL::SSL::SSLContext.new
    context.cert = cert
    context.key = key
    server = OpenSSL::SSL::SSLServer.new(TCPServer.new('127.0.0.1', 0), context)
    thread = Thread.new do
      loop do
        socket = server.accept
        read_request(socket)
        respond(socket)
      rescue OpenSSL::SSL::SSLError, SystemCallError, IOError
        next
      end
    end
    Tempfile.create(['ca', '.pem']) do |file|
      file.write(ca.to_pem)
      file.flush
      yield server.to_io.addr[1], file.path
    end
  ensure
    thread&.kill
    server&.close
  end

  def certificate(subject, key, issuer, issuer_key, ca: false, san: nil)
    cert = OpenSSL::X509::Certificate.new
    cert.version = 2
    cert.serial = rand(1..1_000_000)
    cert.subject = OpenSSL::X509::Name.parse(subject)
    cert.issuer = issuer ? issuer.subject : cert.subject
    cert.public_key = key.public_key
    cert.not_before = Time.now - 60
    cert.not_after = Time.now + 3600
    factory = OpenSSL::X509::ExtensionFactory.new(issuer || cert, cert)
    cert.add_extension(factory.create_extension('basicConstraints', ca ? 'CA:TRUE' : 'CA:FALSE', true))
    cert.add_extension(factory.create_extension('subjectAltName', san)) if san
    cert.sign(issuer_key, OpenSSL::Digest.new('SHA256'))
    cert
  end

  def read_request(socket)
    lines = []
    while (line = socket.gets) && line != "\r\n"
      lines << line
    end
    lines.join
  end

  def respond(socket)
    body = JSON.generate(id: ID, name: 'Stubbed', status: 'paid', timezone: 'UTC', is_active: true)
    socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
    socket.close
  end

  def account_response
    Typhoeus::Response.new(
      mock: true, code: 200, body: JSON.generate(id: ID, name: 'Stubbed', status: 'paid', timezone: 'UTC', is_active: true), headers: { 'Content-Type' => 'application/json' }
    )
  end

  def client(token, **options)
    skip 'CONTRACT_BASE_URL is not set: start `node contract/server.js` and set it to run the contract tests' if BASE_URL.empty?

    TradersPost::Client.new(token, base_url: BASE_URL, **options)
  end

  def mock(path)
    JSON.parse(Net::HTTP.get(URI(BASE_URL + path)))
  end
end
