# frozen_string_literal: true

# Contract tests: the client against the shared mock of the API (contract/server.js).
# Set CONTRACT_BASE_URL (CI sets http://127.0.0.1:8089); without it they are skipped.
# Run: ruby -I lib -I contract_tests contract_tests/contract_test.rb
require 'json'
require 'minitest/autorun'
require 'net/http'
require 'uri'
require 'traderspost'

class ContractTest < Minitest::Test
  BASE_URL = ENV.fetch('CONTRACT_BASE_URL', '').sub(%r{/+\z}, '')
  TOKEN = 'contract-test-token'

  def setup
    skip 'CONTRACT_BASE_URL is not set: start `node contract/server.js` and set it to run the contract tests' if BASE_URL.empty?

    mock('/__reset')
  end

  def test_account_get_sends_the_bearer_token_and_parses_the_account
    account = TradersPost::AccountApi.new(client(TOKEN)).account_get

    assert_instance_of TradersPost::Account, account
    assert_equal '9a4c2e17-3d58-4b60-a1f9-7c0e5d8b3a26', account.id
    assert_equal 'Wage Capital', account.name
    assert_equal true, account.is_active
    assert_equal 'America/New_York', account.timezone
    seen = mock('/__requests')
    assert_equal ['GET /v1/account'], seen.map { |r| "#{r['method']} #{r['path']}" }
    assert_equal "Bearer #{TOKEN}", seen.first['headers']['authorization']
    assert seen.first['headers']['user-agent'].start_with?('traderspost-ruby/'), "unexpected user agent: #{seen.first['headers']['user-agent']}"
  end

  def test_account_get_with_a_wrong_token_raises_an_api_error_with_status_401
    error = assert_raises(TradersPost::ApiError) do
      TradersPost::AccountApi.new(client('wrong-token')).account_get
    end

    assert_equal 401, error.code
    assert_equal 'invalid_token', JSON.parse(error.response_body)['code']
  end

  def test_strategies_enable_passes_the_idempotency_key
    outcome = TradersPost::StrategiesApi.new(client(TOKEN)).strategies_enable('strat-1', idempotency_key: 'key-123')

    assert_equal true, outcome.result.enabled
    assert_equal true, outcome.result.changed
    seen = mock('/__requests')
    assert_equal ['POST /v1/strategies/strat-1/enable'], seen.map { |r| "#{r['method']} #{r['path']}" }
    assert_equal 'key-123', seen.first['headers']['idempotency-key']
    assert_equal "Bearer #{TOKEN}", seen.first['headers']['authorization']
  end

  def test_strategies_enable_with_dry_run_answers_the_previewed_branch
    outcome = TradersPost::StrategiesApi.new(client(TOKEN)).strategies_enable('strat-1', dry_run: true)

    assert_instance_of TradersPost::StrategiesEnablePreviewed, outcome
    assert_equal true, outcome.dry_run
    assert_nil outcome.result
    assert_equal 1, outcome.preview.would_change.length
    assert_equal 'b80bb774-0288-4fda-81f2-01890375a60c', outcome.preview.would_change.first.id
    assert_equal 'Momentum', outcome.preview.would_change.first.name
    seen = mock('/__requests')
    assert_equal ['POST /v1/strategies/strat-1/enable'], seen.map { |r| "#{r['method']} #{r['path']}" }
    assert_equal({ 'dry_run' => 'true' }, seen.first['query'])
  end

  private

  def client(token)
    uri = URI(BASE_URL)
    config = TradersPost::Configuration.new
    config.scheme = uri.scheme
    config.host = "#{uri.host}:#{uri.port}"
    config.access_token = token
    TradersPost::ApiClient.new(config)
  end

  def mock(path)
    JSON.parse(Net::HTTP.get(URI(BASE_URL + path)))
  end
end
