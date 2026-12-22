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

  def test_a_write_cancelled_by_an_error_raised_into_it_has_an_unknown_outcome_and_its_key
    cancel = Class.new(StandardError)
    client = TradersPost::Client.new(TOKEN, http_client: ->(_) { raise cancel, 'stop' })
    error = assert_raises(TradersPost::ConnectionError) { client.strategies.enable(ID, idempotency_key: 'signal-1') }

    assert_equal true, error.outcome_unknown?
    assert_equal false, error.retryable?
    assert_equal 'signal-1', error.idempotency_key
    assert_instance_of cancel, error.cause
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

  def test_a_timeout_around_a_write_still_times_out
    client = TradersPost::Client.new(TOKEN, http_client: ->(_) { Thread.stop })
    error = assert_raises(Timeout::Error) { Timeout.timeout(0.05) { client.strategies.enable(ID, idempotency_key: 'signal-1') } }

    # Ruby raises a new Timeout::Error around what was raised into the call; from 3.3 that one is its cause.
    assert_equal 'signal-1', error.cause.idempotency_key if error.cause
  end

  def answering(status, type, body)
    http = ->(_) { Typhoeus::Response.new(mock: true, code: status, body: body, headers: { 'Content-Type' => type }) }
    TradersPost::Client.new(TOKEN, http_client: http)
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
    hidden = %i[ApiClient Configuration Transport StrategiesApi StrategiesEnableOutcome StrategiesEnableWritten StrategiesEnablePreviewed]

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
      'write 409' => [writes, answered.call(409), false, false],
      'write 500' => [writes, answered.call(500), false, false],
      'write timeout' => [writes, failed.call(:operation_timedout), false, true],
      'write reset' => [writes, failed.call(:recv_error), false, true],
      'write connect failure before sending' => [writes, failed.call(:couldnt_connect), true, false],
      'write DNS failure before sending' => [writes, failed.call(:couldnt_resolve_host), true, false],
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
      'order connect failure before sending' => [orders, failed.call(:couldnt_connect), true, false]
    }

    cases.each do |label, (call, answer, retryable, unknown)|
      http_client = ->(_request) { answer }
      error = assert_raises(TradersPost::Error, label) { call.call(TradersPost::Client.new(TOKEN, http_client: http_client)) }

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
