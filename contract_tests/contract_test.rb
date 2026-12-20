# frozen_string_literal: true

# Contract tests: the client against the shared mock of the API (contract/server.js).
# Set CONTRACT_BASE_URL (CI sets http://127.0.0.1:8089); without it the tests that need the mock are skipped.
# Run: ruby -I lib -I contract_tests contract_tests/contract_test.rb
require 'json'
require 'minitest/autorun'
require 'net/http'
require 'openssl'
require 'socket'
require 'tempfile'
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

  def test_list_all_stops_early_when_only_the_first_items_are_asked_for
    first = client(TOKEN).strategies.list_all(limit: 1).first(1)

    assert_equal ['Momentum'], first.map(&:name)
    assert_equal 1, mock('/__requests').length
  end

  def test_enable_answers_the_written_result_and_sends_the_given_idempotency_key
    enabled = client(TOKEN).strategies.enable(ID, idempotency_key: 'key-123')

    assert_instance_of TradersPost::Enabled, enabled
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

  def test_an_unknown_keyword_names_the_valid_ones
    error = assert_raises(ArgumentError) { TradersPost::Client.new(TOKEN, http_client: ->(_) {}).tickers.list(q: 'AA') }

    assert_includes error.message, 'unknown keyword :q for tickers.list'
    assert_includes error.message, 'valid keywords: query:'
    assert_includes error.message, 'did you mean query:?'
  end

  def test_an_error_of_a_write_carries_the_idempotency_key_it_was_sent_with
    timeout = ->(_) { Typhoeus::Response.new(mock: true, code: 0, return_code: :operation_timedout) }
    client = TradersPost::Client.new(TOKEN, http_client: timeout, max_retries: 0)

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

    assert_raises(ArgumentError) { strategies.enable(ID, dry_run: true) }
    assert_raises(ArgumentError) { strategies.list(unknown: 1) }
    assert_empty mock('/__requests')
  end

  def test_the_generated_plumbing_is_not_public
    hidden = %i[ApiClient ApiError Configuration Transport StrategiesApi StrategiesEnableOutcome StrategiesEnableWritten StrategiesEnablePreviewed]

    assert_empty TradersPost.constants & hidden
    assert_raises(NameError) { TradersPost::ApiClient }
  end

  {
    401 => [TradersPost::AuthenticationError, 'unauthorized'],
    402 => [TradersPost::PermissionError, 'payment_required'],
    403 => [TradersPost::PermissionError, 'forbidden'],
    404 => [TradersPost::NotFoundError, 'not_found'],
    409 => [TradersPost::ConflictError, 'conflict'],
    422 => [TradersPost::ValidationError, 'unprocessable_content'],
    500 => [TradersPost::ServerError, 'internal_server_error'],
    502 => [TradersPost::ServerError, 'bad_gateway'],
    503 => [TradersPost::ServerError, 'service_unavailable']
  }.each do |status, (error_class, code)|
    define_method("test_a_#{status}_raises_#{error_class.name.split('::').last}") do
      error = assert_raises(error_class) { client(TOKEN, max_retries: 0).strategies.get("00000000-0000-0000-0000-000000000#{status}") }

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
    error = assert_raises(TradersPost::RateLimitError) { client(TOKEN, max_retries: 0).strategies.get('00000000-0000-0000-0000-000000000429') }

    assert_equal 429, error.status
    assert_equal 1, error.retry_after
    assert_predicate error, :retryable?
  end

  def test_a_503_is_retried_and_the_write_carries_the_same_key_both_times
    enabled = client(TOKEN).strategies.enable('00000000-0000-0000-0000-00000000f503')

    assert_equal true, enabled.enabled
    seen = mock('/__requests')
    assert_equal 2, seen.length
    refute_nil seen[0]['headers']['idempotency-key']
    assert_equal seen[0]['headers']['idempotency-key'], seen[1]['headers']['idempotency-key']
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

  def test_a_read_is_retried_after_a_502_and_after_a_503_once
    answers = [
      Typhoeus::Response.new(mock: true, code: 502, body: '{}'),
      Typhoeus::Response.new(mock: true, code: 503, body: '{}'),
      account_response
    ]
    http_client = ->(_request) { answers.shift }

    assert_equal 'Stubbed', TradersPost::Client.new(TOKEN, http_client: http_client, max_retries: 2).account.get.name
  end

  def test_a_write_is_retried_after_a_connection_failure_before_the_request_was_sent_but_not_after_a_timeout
    sent = []
    refused = ->(request) { sent << request && Typhoeus::Response.new(mock: true, code: 0, return_code: :couldnt_connect) }
    timeout = ->(request) { sent << request && Typhoeus::Response.new(mock: true, code: 0, return_code: :operation_timedout) }

    assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, http_client: refused, max_retries: 1).strategies.enable(ID) }
    assert_equal 2, sent.length
    assert_equal sent[0].options[:headers][:'Idempotency-Key'], sent[1].options[:headers][:'Idempotency-Key']

    sent.clear
    assert_raises(TradersPost::TimeoutError) { TradersPost::Client.new(TOKEN, http_client: timeout, max_retries: 1).strategies.enable(ID) }
    assert_equal 1, sent.length
  end

  def test_a_read_is_retried_after_a_502_by_the_mock
    assert_raises(TradersPost::ServerError) { client(TOKEN, max_retries: 1).strategies.get('00000000-0000-0000-0000-000000000502') }

    assert_equal 2, mock('/__requests').length
  end

  def test_an_order_is_retried_only_after_a_429_or_an_unsent_connection_failure
    {
      'a 503 with Retry-After' => Typhoeus::Response.new(mock: true, code: 503, headers: { 'Retry-After' => '0' }, body: '{}'),
      'a 504' => Typhoeus::Response.new(mock: true, code: 504, body: '{}'),
      'a timeout' => Typhoeus::Response.new(mock: true, code: 0, return_code: :operation_timedout)
    }.each do |label, answer|
      sent = []
      http_client = ->(request) { sent << request && answer }

      assert_raises(TradersPost::Error, label) { TradersPost::Client.new(TOKEN, http_client: http_client).orders.create('acct', TradersPost::CreateOrderInput.new(symbol: 'AAPL')) }
      assert_equal 1, sent.length, "#{label} must not be retried"
    end

    answers = [Typhoeus::Response.new(mock: true, code: 429, headers: { 'Retry-After' => '0' }, body: '{}'), Typhoeus::Response.new(mock: true, code: 0, return_code: :couldnt_connect),
               Typhoeus::Response.new(mock: true, code: 200, body: '{}', headers: { 'Content-Type' => 'application/json' })]
    keys = []
    http_client = ->(request) { keys << request.options[:headers][:'Idempotency-Key'] && answers.shift }
    assert_raises(TradersPost::Error) { TradersPost::Client.new(TOKEN, http_client: http_client).positions.close_all('acct') }

    assert_equal 3, keys.length
    assert_equal 1, keys.uniq.length
  end

  def test_a_write_that_is_rate_limited_once_is_retried_after_the_wait
    started = Time.now
    enabled = client(TOKEN).strategies.enable('00000000-0000-0000-0000-00000000f429')

    assert_equal true, enabled.enabled
    assert_operator Time.now - started, :>=, 0.9, 'Retry-After: 1 is honored'
    seen = mock('/__requests')
    assert_equal 2, seen.length
    assert_equal seen[0]['headers']['idempotency-key'], seen[1]['headers']['idempotency-key']
  end

  def test_a_read_is_retried_after_a_504_and_a_broken_connection_without_waiting_when_the_api_says_zero
    answers = [
      Typhoeus::Response.new(mock: true, code: 0, return_code: :couldnt_connect),
      Typhoeus::Response.new(mock: true, code: 504, headers: { 'Retry-After' => '0' }, body: '{"status":504,"code":"gateway_timeout"}'),
      account_response
    ]
    sent = []
    http_client = ->(request) { sent << request && answers.shift }

    account = TradersPost::Client.new(TOKEN, http_client: http_client).account.get

    assert_equal 'Stubbed', account.name
    assert_equal 3, sent.length
    assert_empty answers
  end

  def test_an_unknown_outcome_is_not_retried
    body = JSON.generate(status: 503, code: 'outcome_unknown', outcome_unknown: true)
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 503, headers: { 'Retry-After' => '0' }, body: body) }

    error = assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client).strategies.enable(ID) }

    assert_equal 'outcome_unknown', error.code
  end

  def test_max_retries_zero_turns_retries_off
    assert_raises(TradersPost::ServerError) { client(TOKEN, max_retries: 0).strategies.enable('00000000-0000-0000-0000-00000000f503') }

    assert_equal 1, mock('/__requests').length
  end

  def test_the_last_error_is_raised_when_the_retries_run_out
    assert_raises(TradersPost::ServerError) { client(TOKEN, max_retries: 1).strategies.get('00000000-0000-0000-0000-000000000503') }

    assert_equal 2, mock('/__requests').length
  end

  def test_an_unreachable_host_is_a_connection_error
    error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, base_url: 'http://127.0.0.1:9', max_retries: 0).account.get }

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

  def test_a_value_the_api_methods_refuse_is_a_validation_error_with_a_readable_message
    error = assert_raises(TradersPost::ValidationError) { client(TOKEN).strategies.list(limit: 100_000) }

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

    assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client, max_retries: 0).quotes.list('acct', %w[AAPL MSFT]) }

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

  def test_tls_proxy_and_verify_options_reach_the_request
    sent = []
    http_client = ->(request) { sent << request && account_response }
    TradersPost::Client.new(TOKEN, http_client: http_client, ca_file: '/etc/ca.pem', proxy: 'http://proxy:3128', verify_ssl: false).account.get

    options = sent.first.options
    assert_equal '/etc/ca.pem', options[:cainfo]
    assert_equal 'http://proxy:3128', options[:proxy]
    assert_equal false, options[:ssl_verifypeer]
    assert_equal 0, options[:ssl_verifyhost]
  end

  def test_the_sleeper_is_called_with_the_wait_instead_of_sleeping
    answers = [Typhoeus::Response.new(mock: true, code: 503, headers: { 'Retry-After' => '2' }, body: '{}'), account_response]
    waited = []

    TradersPost::Client.new(TOKEN, http_client: ->(_request) { answers.shift }, sleeper: ->(seconds) { waited << seconds }).account.get

    assert_equal [2.0], waited
  end

  def test_an_error_page_that_is_not_a_problem_still_has_a_message_and_a_request_id
    http_client = ->(_request) { Typhoeus::Response.new(mock: true, code: 500, headers: { 'Request-Id' => 'edge-1' }, body: '<html>boom</html>') }

    error = assert_raises(TradersPost::ServerError) { TradersPost::Client.new(TOKEN, http_client: http_client, max_retries: 0).account.get }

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

  def test_the_base_url_is_read_from_the_environment
    previous = ENV.fetch('TRADERSPOST_BASE_URL', nil)
    ENV['TRADERSPOST_BASE_URL'] = BASE_URL
    sent = []

    TradersPost::Client.new(TOKEN, http_client: ->(request) { sent << request && account_response }).account.get

    assert_equal "#{BASE_URL}/v1/account", sent.first.base_url
  ensure
    previous.nil? ? ENV.delete('TRADERSPOST_BASE_URL') : ENV['TRADERSPOST_BASE_URL'] = previous
  end

  def test_a_custom_ca_file_is_trusted_and_without_it_the_failure_says_so
    with_tls_server do |port, ca_file|
      url = "https://127.0.0.1:#{port}"

      error = assert_raises(TradersPost::ConnectionError) { TradersPost::Client.new(TOKEN, base_url: url, max_retries: 0).account.get }
      assert_match(/TLS verification failed/, error.message)
      assert_equal 'Stubbed', TradersPost::Client.new(TOKEN, base_url: url, ca_file: ca_file, max_retries: 0).account.get.name
    end
  end

  def test_verify_ssl_false_accepts_an_untrusted_certificate
    with_tls_server do |port, _ca_file|
      assert_equal 'Stubbed', TradersPost::Client.new(TOKEN, base_url: "https://127.0.0.1:#{port}", verify_ssl: false, max_retries: 0).account.get.name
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

    account = TradersPost::Client.new(TOKEN, base_url: 'http://api.invalid', proxy: "http://127.0.0.1:#{proxy.addr[1]}", max_retries: 0).account.get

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

    error = assert_raises(ArgumentError) { TradersPost::Client.new }
    assert_match(/TRADERSPOST_TOKEN/, error.message)
    assert_raises(ArgumentError) { TradersPost::Client.new('') }
  ensure
    ENV['TRADERSPOST_TOKEN'] = previous unless previous.nil?
  end

  def test_the_token_is_read_from_the_environment
    previous = ENV.fetch('TRADERSPOST_TOKEN', nil)
    ENV['TRADERSPOST_TOKEN'] = TOKEN

    assert_equal 'Wage Capital', TradersPost::Client.new(base_url: BASE_URL).account.get.name
  ensure
    previous.nil? ? ENV.delete('TRADERSPOST_TOKEN') : ENV['TRADERSPOST_TOKEN'] = previous
  end

  def test_the_options_are_checked
    assert_raises(ArgumentError) { TradersPost::Client.new(TOKEN, timeout: 0) }
    assert_raises(ArgumentError) { TradersPost::Client.new(TOKEN, max_retries: -1) }
    assert_raises(ArgumentError) { TradersPost::Client.new(TOKEN, base_url: 'not a url') }
    assert_raises(ArgumentError) { TradersPost::Client.new(TOKEN, http_client: 'nope') }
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
