# frozen_string_literal: true

# The OAuth helpers against the shared mock of the API (contract/server.js), which answers the OAuth endpoints with fixed client ids, codes
# and refresh tokens. Set CONTRACT_BASE_URL (CI sets http://127.0.0.1:8089); without it the tests are skipped.
# Run: ruby -w -I lib -I contract_tests contract_tests/oauth_contract_test.rb
require 'json'
require 'minitest/autorun'
require 'net/http'
require 'uri'
require 'traderspost'
require 'traderspost/oauth'

class OAuthContractTest < Minitest::Test
  BASE_URL = ENV.fetch('CONTRACT_BASE_URL', '').sub(%r{/+\z}, '')
  OAuthApi = TradersPost::OAuth

  def setup
    skip 'CONTRACT_BASE_URL is not set' if BASE_URL.empty?
    mock('/__reset')
  end

  def helpers(**options)
    OAuthApi.new(base_url: BASE_URL, **options)
  end

  def mock(path)
    JSON.parse(Net::HTTP.get(URI("#{BASE_URL}#{path}")))
  end

  def test_signing_in_from_the_authorization_request_to_a_refreshed_token
    meta = helpers(client_id: 'contract-public').discover

    assert meta.authorization_response_iss_parameter_supported
    assert meta.token_endpoint.end_with?('/oauth/token')
    oauth = helpers(client_id: 'contract-public').with_metadata(meta)
    request = oauth.new_authorization_request(redirect_uri: 'https://app.example/cb', scopes: TradersPost::Scope.defaults)

    assert request.url.start_with?("#{meta.authorization_endpoint}?")
    code = OAuthApi.parse_callback("https://app.example/cb?code=contract-code&state=#{URI.encode_www_form_component(request.state)}&iss=#{URI.encode_www_form_component(meta.issuer)}",
                                   state: request.state, issuer: meta.issuer)
    tokens = oauth.exchange(code: code, redirect_uri: 'https://app.example/cb', code_verifier: request.code_verifier)

    assert_equal 'contract-access-1', tokens.access_token
    assert_equal 'contract-refresh', tokens.refresh_token
    refute tokens.expired?
    sent = URI.decode_www_form(mock('/__requests').find { |r| r['path'] == '/oauth/token' }['body']).to_h
    challenge = URI.decode_www_form(URI.parse(request.url).query).to_h['code_challenge']
    assert_equal challenge, OAuthApi.code_challenge(sent['code_verifier'])
    assert_equal request.code_verifier, sent['code_verifier']
    assert_nil mock('/__requests').find { |r| r['path'] == '/oauth/token' }['headers']['authorization']

    renewed = oauth.refresh(refresh_token: tokens.refresh_token, scopes: [TradersPost::Scope::READ_ACCOUNT])

    assert_equal 'contract-access-2', renewed.access_token
    assert_equal 'contract-refresh-2', renewed.refresh_token
    assert_equal 1, renewed.scopes.length
  end

  def test_a_confidential_app_proves_itself_as_post_or_basic_and_a_wrong_secret_is_refused
    %i[client_secret_post client_secret_basic].each do |method|
      helpers(client_id: 'contract-confidential', client_secret: 'contract-secret', client_auth: method).refresh(refresh_token: 'contract-refresh')
      wrong = helpers(client_id: 'contract-confidential', client_secret: 'wrong', client_auth: method)
      error = assert_raises(TradersPost::OAuthError) { wrong.refresh(refresh_token: 'contract-refresh') }

      assert_equal 'invalid_client', error.code
      assert_equal 401, error.status
      assert_equal(method == :client_secret_basic, error.challenge.to_s.start_with?('Basic'), "#{method}: #{error.challenge.inspect}")
    end
  end

  def test_the_errors_of_the_token_endpoint_are_oauth_errors
    oauth = helpers(client_id: 'contract-public')
    verifier = OAuthApi.new_code_verifier
    {
      'a used code' => [-> { oauth.exchange(code: 'contract-used-code', redirect_uri: 'https://a/cb', code_verifier: verifier) }, 'invalid_grant'],
      'a revoked refresh token' => [-> { oauth.refresh(refresh_token: 'contract-revoked') }, 'invalid_grant'],
      'a scope the grant never had' => [-> { oauth.refresh(refresh_token: 'contract-refresh', scopes: ['read:everything']) }, 'invalid_scope'],
      'another resource' => [-> { oauth.refresh(refresh_token: 'contract-refresh', resource: 'https://other.example/') }, 'invalid_target']
    }.each do |name, (call, code)|
      error = assert_raises(TradersPost::OAuthError, name, &call)

      assert_equal code, error.code, name
      assert_equal 400, error.status, name
    end
    error = assert_raises(TradersPost::OAuthError) { helpers(client_id: 'contract-limited').refresh(refresh_token: 'contract-refresh') }

    assert_equal 'temporarily_unavailable', error.code
    assert_equal 429, error.status
    assert_equal 1.0, error.retry_after
  end

  def test_the_refresh_token_rotates_and_an_old_one_revokes_the_chain
    oauth = helpers(client_id: 'contract-public')
    chain = 'contract-rot-ruby'
    first = oauth.refresh(refresh_token: "#{chain}.0")

    assert_equal "#{chain}.1", first.refresh_token
    assert_equal "#{chain}.2", oauth.refresh(refresh_token: first.refresh_token).refresh_token
    ["#{chain}.0", "#{chain}.2"].each do |token|
      error = assert_raises(TradersPost::OAuthError, token) { oauth.refresh(refresh_token: token) }

      assert_equal 'invalid_grant', error.code, token
      assert_equal 400, error.status, token
    end
  end

  def test_registering_an_app_and_reading_the_protected_resource
    oauth = helpers
    public_app = oauth.register(name: 'My app', redirect_uris: ['https://app.example/cb'])

    assert_equal 'contract-public', public_app.client_id
    assert_nil public_app.client_secret
    confidential = oauth.register(redirect_uris: ['https://app.example/cb'], client_auth: :client_secret_post)

    assert_equal 'contract-secret', confidential.client_secret
    error = assert_raises(TradersPost::OAuthError) { oauth.register(redirect_uris: Array.new(21, 'https://a/cb')) }

    assert_equal 'invalid_redirect_uri', error.code
    assert_equal 1, oauth.protected_resource.authorization_servers.length
  end
end
