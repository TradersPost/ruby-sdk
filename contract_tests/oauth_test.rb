# frozen_string_literal: true

# The OAuth helpers: the request they build, the redirect they read, the token requests they send and the errors they raise. No network:
# the requests go to a stub, except the redirect test, which uses a loopback socket.
# Run: ruby -w -I lib -I contract_tests contract_tests/oauth_test.rb
require 'base64'
require 'json'
require 'zlib'
require 'stringio'
require 'minitest/autorun'
require 'socket'
require 'timeout'
require 'uri'
require 'traderspost'
require 'traderspost/oauth'

VECTORS = JSON.parse(File.read(File.expand_path('fixtures/oauth_vectors.json', __dir__))).freeze

class OAuthTest < Minitest::Test
  GOOD_TOKEN = '{"access_token":"a1","token_type":"Bearer","expires_in":3600,"refresh_token":"r2","scope":"read:account read:trading"}'
  OAuthApi = TradersPost::OAuth

  # Answers every request with one reply and keeps what it was sent.
  class Stub
    attr_accessor :status, :reply, :headers, :return_code
    attr_reader :requests

    def initialize(status = 200, reply = GOOD_TOKEN)
      @status = status
      @reply = reply
      @headers = {}
      @requests = []
    end

    def call(request)
      @requests << request
      Typhoeus::Response.new(code: @status, body: @reply, response_headers: header_text, return_code: @return_code || :ok)
    end

    def last
      @requests.last
    end

    def form
      URI.decode_www_form(last.options[:body].to_s).to_h
    end

    def header(name)
      last.options[:headers].find { |key, _| key.casecmp?(name) }&.last
    end

    private

    def header_text
      "HTTP/1.1 #{@status} X\r\n" + @headers.map { |name, value| "#{name}: #{value}\r\n" }.join + "\r\n"
    end
  end

  def oauth(stub, **options)
    OAuthApi.new(base_url: 'http://127.0.0.1:9', http_client: stub, **options)
  end

  def verifier
    VECTORS['pkce']['verifier']
  end

  def test_an_address_error_of_the_http_client_is_not_kept_as_the_cause
    stub = ->(_) { raise URI::InvalidURIError, 'bad URI https://proxy:hunter2@example.com' }
    error = assert_raises(TradersPost::InvalidArgumentError) { oauth(stub, client_id: 'a').refresh(refresh_token: 'r') }

    assert_nil error.cause
    refute_includes error.full_message(highlight: false), 'hunter2'
  end

  def test_a_base_url_with_a_query_or_a_fragment_is_refused
    ['https://api.example?x=1', 'https://api.example/v?', 'https://api.example#f'].each do |url|
      assert_raises(TradersPost::ConfigurationError, url) { OAuthApi.new(base_url: url) }
    end
  end

  def test_a_gzipped_oauth_answer_is_read
    out = StringIO.new.binmode
    writer = Zlib::GzipWriter.new(out)
    writer.write('{"client_id":"app-1"}')
    writer.close
    server = TCPServer.new('127.0.0.1', 0)
    api = Thread.new do
      socket = server.accept
      socket.readpartial(65_536)
      socket.write("HTTP/1.1 201 Created\r\nContent-Encoding: identity, gzip\r\nContent-Length: #{out.string.bytesize}\r\nConnection: close\r\n\r\n")
      socket.write(out.string)
      socket.close
    end

    assert_equal 'app-1', OAuthApi.new(base_url: "http://127.0.0.1:#{server.addr[1]}").register(redirect_uris: ['https://app.example/cb']).client_id
    api.join
  ensure
    server&.close
  end

  def test_the_code_challenge_is_the_one_of_the_rfc7636_example
    assert_equal VECTORS['pkce']['challenge'], OAuthApi.code_challenge(verifier)
  end

  def test_a_code_verifier_is_random_and_allowed_by_the_standard
    first = OAuthApi.new_code_verifier

    assert_match(/\A[A-Za-z0-9\-._~]{43}\z/, first)
    refute_equal first, OAuthApi.new_code_verifier
  end

  def test_the_scopes_and_the_defaults_are_the_ones_of_the_api
    assert_equal VECTORS['scopes'], TradersPost::Scope::ALL
    assert_equal VECTORS['defaultScopes'], TradersPost::Scope.defaults
    assert_equal 'write:trading:live', TradersPost::Scope::WRITE_TRADING_LIVE
  end

  def test_the_oauth_names_are_public
    %i[Scope OAuth OAuthError].each { |name| assert_includes TradersPost.constants, name }
    assert_operator TradersPost::OAuthError, :<, TradersPost::Error
    refute_operator TradersPost::OAuthError, :<, TradersPost::ApiError
  end

  def test_an_authorization_request_carries_pkce_and_a_state
    request = OAuthApi.new(client_id: 'app-1').new_authorization_request(
      redirect_uri: 'https://app.example/cb', scopes: [TradersPost::Scope::READ_ACCOUNT, TradersPost::Scope::WRITE_TRADING_LIVE],
      resource: 'https://api.traderspost.io/'
    )

    assert request.url.start_with?("#{OAuthApi::DEFAULT_AUTHORIZATION_URL}?")
    query = URI.decode_www_form(URI.parse(request.url).query).to_h
    assert_equal(
      { 'response_type' => 'code', 'client_id' => 'app-1', 'redirect_uri' => 'https://app.example/cb', 'scope' => 'read:account write:trading:live',
        'state' => request.state, 'code_challenge' => OAuthApi.code_challenge(request.code_verifier), 'code_challenge_method' => 'S256',
        'resource' => 'https://api.traderspost.io/' }, query
    )
    assert_operator request.state.length, :>=, 32
    assert_match(/\A[A-Za-z0-9\-._~]{43}\z/, request.code_verifier)
  end

  def test_an_authorization_request_without_scopes_leaves_them_out_so_the_server_asks_for_the_read_ones
    request = OAuthApi.new(client_id: 'app-1').new_authorization_request(redirect_uri: 'https://app.example/cb', state: 'mine')
    query = URI.decode_www_form(URI.parse(request.url).query).to_h

    refute query.key?('scope')
    assert_equal 'mine', query['state']
    assert_equal 'mine', request.state
  end

  def test_an_authorization_request_for_another_server_needs_its_sign_in_page
    other = OAuthApi.new(client_id: 'app-1', base_url: 'http://127.0.0.1:9')
    assert_raises(TradersPost::InvalidArgumentError) { other.new_authorization_request(redirect_uri: 'https://app.example/cb') }

    meta = OAuthApi::OAuthMetadata.new(authorization_endpoint: 'http://127.0.0.1:9/oauth/authorize', token_endpoint: 'http://127.0.0.1:9/oauth/token', registration_endpoint: '')
    request = other.with_metadata(meta).new_authorization_request(redirect_uri: 'https://app.example/cb')

    assert request.url.start_with?('http://127.0.0.1:9/oauth/authorize?')
  end

  def test_an_authorization_request_needs_a_client_id_and_a_redirect_uri
    assert_raises(TradersPost::InvalidArgumentError) { OAuthApi.new.new_authorization_request(redirect_uri: 'https://a/cb') }
    assert_raises(TradersPost::InvalidArgumentError) { OAuthApi.new(client_id: 'a').new_authorization_request(redirect_uri: '') }
  end

  def test_the_redirect_is_read_as_the_vectors_say
    callbacks = VECTORS['callbacks']
    callbacks['cases'].each do |c|
      parse = -> { OAuthApi.parse_callback(c['url'], state: callbacks['state'], issuer: callbacks['issuer']) }
      if c['code']
        assert_equal c['code'], parse.call, c['name']
      elsif c['error']
        error = assert_raises(TradersPost::OAuthError, c['name']) { parse.call }
        assert_equal c['error'], error.code
        c['description'] ? assert_equal(c['description'], error.description) : assert_nil(error.description)
        assert_equal 0, error.status
      else
        want = { 'state' => 'state_mismatch', 'issuer' => 'issuer_mismatch', 'code' => 'missing_code' }.fetch(c['failure'])
        error = assert_raises(TradersPost::OAuthError, c['name']) { parse.call }
        assert_equal want, error.code, c['name']
        assert_equal 0, error.status, c['name']
        refute error.retryable?, c['name']
      end
    end
  end

  def test_a_callback_needs_the_state_and_the_issuer_to_compare_with
    assert_raises(TradersPost::InvalidArgumentError) { OAuthApi.parse_callback('https://a.example/cb?code=x', state: '', issuer: 'https://api.example') }
    assert_raises(TradersPost::InvalidArgumentError) { OAuthApi.parse_callback('https://a.example/cb?code=x&state=s', state: 's', issuer: '') }
    assert_raises(TradersPost::InvalidArgumentError) { OAuthApi.parse_callback('http://[bad', state: 's', issuer: 'i') }
    ['/cb?code=x&state=s&iss=i', 'cb?code=x&state=s&iss=i', '', '   '].each do |url|
      assert_raises(TradersPost::InvalidArgumentError, url.inspect) { OAuthApi.parse_callback(url, state: 's', issuer: 'i') }
    end
  end

  def test_the_state_is_checked_before_the_issuer_and_the_issuer_before_the_servers_error
    url = 'https://a.example/cb?error=access_denied&state=other&iss=evil'

    assert_equal 'state_mismatch', assert_raises(TradersPost::OAuthError) { OAuthApi.parse_callback(url, state: 's', issuer: 'i') }.code
    assert_equal 'issuer_mismatch', assert_raises(TradersPost::OAuthError) { OAuthApi.parse_callback(url.sub('other', 's'), state: 's', issuer: 'i') }.code
  end

  def test_a_public_app_exchanges_the_code_with_its_client_id_and_the_verifier_and_no_secret
    stub = Stub.new
    before = Time.now
    set = oauth(stub, client_id: 'app-1').exchange(code: 'c1', redirect_uri: 'https://app.example/cb', code_verifier: verifier, resource: 'https://api.traderspost.io/')

    assert_equal(
      { 'grant_type' => 'authorization_code', 'code' => 'c1', 'redirect_uri' => 'https://app.example/cb', 'code_verifier' => verifier,
        'client_id' => 'app-1', 'resource' => 'https://api.traderspost.io/' }, stub.form
    )
    assert_nil stub.header('Authorization')
    assert_equal :post, stub.last.options[:method]
    assert_equal 'http://127.0.0.1:9/oauth/token', stub.last.base_url
    assert_equal 'application/x-www-form-urlencoded', stub.header('Content-Type')
    assert_equal 'application/json', stub.header('Accept')
    assert_equal "traderspost-ruby/#{TradersPost::VERSION}", stub.header('User-Agent')
    assert_equal false, stub.last.options[:followlocation]
    assert_equal 'a1', set.access_token
    assert_equal 'r2', set.refresh_token
    assert_equal %w[read:account read:trading], set.scopes
    assert_operator set.expires_at, :>=, before + 3599
    refute set.expired?
    assert set.expired?(7200)
  end

  def test_a_confidential_app_sends_its_secret_in_the_body_or_as_basic_never_both
    stub = Stub.new
    post = oauth(stub, client_id: 'app 1', client_secret: 's:3cret')
    post.exchange(code: 'c', redirect_uri: 'https://a/cb', code_verifier: verifier)

    assert_equal 's:3cret', stub.form['client_secret']
    assert_equal 'app 1', stub.form['client_id']
    assert_nil stub.header('Authorization')

    basic = oauth(stub, client_id: 'app 1', client_secret: 's:3cret', client_auth: :client_secret_basic)
    basic.exchange(code: 'c', redirect_uri: 'https://a/cb', code_verifier: verifier)

    assert_equal 'app+1:s%3A3cret', Base64.strict_decode64(stub.header('Authorization').delete_prefix('Basic '))
    refute stub.form.key?('client_secret')
    refute stub.form.key?('client_id')
  end

  def test_the_basic_credentials_are_encoded_as_the_vector_says
    vector = VECTORS['basic']
    stub = Stub.new
    oauth(stub, client_id: vector['clientId'], client_secret: vector['clientSecret'], client_auth: :client_secret_basic)
      .refresh(refresh_token: 'r1')

    assert_equal vector['authorization'], stub.header('Authorization')
    assert_equal vector['encoded'], Base64.strict_decode64(stub.header('Authorization').delete_prefix('Basic '))
  end

  def test_a_secret_without_a_method_is_sent_in_the_body
    stub = Stub.new
    oauth(stub, client_id: 'app-1', client_secret: 'shh').refresh(refresh_token: 'r1')

    assert_equal 'shh', stub.form['client_secret']
    assert_equal 'app-1', stub.form['client_id']
    assert_nil stub.header('Authorization')
  end

  def test_a_refresh_keeps_the_old_refresh_token_when_the_answer_has_no_new_one_and_can_ask_for_fewer_scopes
    stub = Stub.new(200, '{"access_token":"a9","token_type":"Bearer","expires_in":60,"scope":"read:account"}')
    set = oauth(stub, client_id: 'app-1').refresh(refresh_token: 'r1', scopes: [TradersPost::Scope::READ_ACCOUNT])

    assert_equal({ 'grant_type' => 'refresh_token', 'refresh_token' => 'r1', 'scope' => 'read:account', 'client_id' => 'app-1' }, stub.form)
    assert_equal 'a9', set.access_token
    assert_equal 'r1', set.refresh_token
  end

  def test_an_error_of_the_token_endpoint_is_an_oauth_error_with_the_status_the_challenge_and_the_wait
    stub = Stub.new(429, '{"error":"temporarily_unavailable","error_description":"Too many requests."}')
    stub.headers = { 'Retry-After' => '7', 'WWW-Authenticate' => 'Basic realm="oauth"' }
    error = assert_raises(TradersPost::OAuthError) { oauth(stub, client_id: 'app-1').refresh(refresh_token: 'r1') }

    assert_equal 'temporarily_unavailable', error.code
    assert_equal 429, error.status
    assert_equal 7.0, error.retry_after
    assert_equal 'Basic realm="oauth"', error.challenge
    assert_equal 'Too many requests.', error.description
    assert_includes error.message, 'temporarily_unavailable'
    refute_includes error.message, 'r1'
    refute_kind_of TradersPost::ApiError, error
  end

  def test_an_answer_that_is_not_oauth_is_a_bad_response
    [[500, '<html>oops</html>'], [200, 'not json'], [200, '[]'], [200, '{"token_type":"Bearer"}'], [200, '{"access_token":""}'],
     [200, "{\"access_token\":\"#{'x' * (1 << 20)}\"}"]].each do |status, body|
      error = assert_raises(TradersPost::OAuthError, body) { oauth(Stub.new(status, body), client_id: 'a').refresh(refresh_token: 'r1') }

      assert_equal 'bad_response', error.code
      assert_equal status, error.status
    end
  end

  def test_a_token_answer_with_odd_secondary_fields_still_gives_the_tokens
    stub = Stub.new(200, '{"access_token":"a1","token_type":null,"expires_in":"3600","scope":null,"refresh_token":null}')
    set = oauth(stub, client_id: 'app-1').refresh(refresh_token: 'r1')

    assert_equal 'a1', set.access_token
    assert_equal 'Bearer', set.token_type
    assert_equal [], set.scopes
    assert_equal 'r1', set.refresh_token
    assert_in_delta Time.now + 3600, set.expires_at, 5
    [[], {}, 7, true, 'junk', nil, -5, 0, 'NaN', '-1'].each do |expires_in|
      stub.reply = JSON.generate({ access_token: 'a1', expires_in: expires_in, scope: 7, token_type: 5, refresh_token: 9 })
      set = oauth(stub, client_id: 'app-1').refresh(refresh_token: 'r1')

      assert_equal 'a1', set.access_token, expires_in.inspect
      assert_equal [], set.scopes
      assert_equal 'r1', set.refresh_token
    end
    stub.reply = '{"access_token":"a1","expires_in":1.5e3,"token_type":"bEaReR"}'

    assert_in_delta Time.now + 1500, oauth(stub, client_id: 'app-1').refresh(refresh_token: 'r1').expires_at, 5
  end

  def test_a_lifetime_that_is_not_one_means_no_expiry_and_a_huge_one_is_cut
    stub = Stub.new
    o = oauth(stub, client_id: 'app-1')
    ['NaN', 'abc', nil, [], true].each do |value|
      stub.reply = JSON.generate({ access_token: 'a1', expires_in: value })

      assert_nil o.refresh(refresh_token: 'r1').expires_at, value.inspect
    end
    [-5, 0, '-1', '0', -1.5, '-1e30'].each do |value|
      stub.reply = JSON.generate({ access_token: 'a1', expires_in: value })
      set = o.refresh(refresh_token: 'r1')

      refute_nil set.expires_at, value.inspect
      assert set.expired?, "#{value.inspect} means expired now, not never"
    end
    ['1e30', '9223372036854775807', '99999999999999999999999999', 1e30, 9_223_372_036_854_775_807].each do |value|
      stub.reply = %({"access_token":"a1","expires_in":#{value.is_a?(String) ? value : value.inspect}})
      set = o.refresh(refresh_token: 'r1')

      assert_in_delta Time.now + 315_360_000, set.expires_at, 5, value.inspect
    end
  end

  def test_a_token_that_is_not_a_bearer_is_a_bad_response
    error = assert_raises(TradersPost::OAuthError) { oauth(Stub.new(200, '{"access_token":"a1","token_type":"mac"}'), client_id: 'a').refresh(refresh_token: 'r1') }

    assert_equal 'bad_response', error.code
    assert_equal 200, error.status
    refute_includes error.message, 'a1'
    assert_equal 'a1', oauth(Stub.new(200, '{"access_token":"a1","token_type":"BEARER"}'), client_id: 'a').refresh(refresh_token: 'r1').access_token
  end

  def test_only_a_429_is_retryable
    [[429, true], [503, false], [500, false], [400, false], [401, false]].each do |status, retryable|
      error = assert_raises(TradersPost::OAuthError) { oauth(Stub.new(status, '{"error":"x"}'), client_id: 'a').refresh(refresh_token: 'r1') }

      assert_equal retryable, error.retryable?, status.to_s
    end
    refute TradersPost::OAuthError.new(code: 'access_denied').retryable?
  end

  def test_the_wait_of_a_429_is_read_from_delta_seconds_or_an_http_date_and_cut
    stub = Stub.new(429, '{"error":"temporarily_unavailable"}')
    o = oauth(stub, client_id: 'a')
    wait = lambda do |value|
      stub.headers = { 'Retry-After' => value }
      assert_raises(TradersPost::OAuthError) { o.refresh(refresh_token: 'r1') }.retry_after
    end

    assert_equal 7.0, wait.call('7')
    assert_in_delta 90, wait.call((Time.now + 90).httpdate), 3
    assert_nil wait.call('-5')
    assert_nil wait.call('NaN')
    assert_nil wait.call('soon')
    assert_equal 315_360_000.0, wait.call('1e30')
    assert_equal 315_360_000.0, wait.call('9223372036854775807')
    assert_equal 315_360_000.0, wait.call((Time.now + 10_000_000_000).httpdate)
  end

  def test_a_stalled_server_is_a_timeout_not_an_oauth_error
    server = TCPServer.new('127.0.0.1', 0)
    stalled = Thread.new { server.accept }
    started = Time.now
    error = assert_raises(TradersPost::TimeoutError) do
      OAuthApi.new(client_id: 'a', base_url: "http://127.0.0.1:#{server.addr[1]}", timeout: 0.3).refresh(refresh_token: 'r1')
    end

    refute_kind_of TradersPost::OAuthError, error
    assert_operator Time.now - started, :<, 10
  ensure
    stalled&.kill
    server&.close
  end

  def test_the_issuer_of_the_metadata_is_exactly_the_address_it_was_read_from
    base = 'http://127.0.0.1:9'
    assert_equal base, oauth(Stub.new(200, JSON.generate(issuer: base))).discover.issuer
    ["#{base}/", 'http://127.0.0.1:10', 'https://127.0.0.1:9', "#{base}//", 'HTTP://127.0.0.1:9', ''].each do |issuer|
      error = assert_raises(TradersPost::OAuthError, issuer) { oauth(Stub.new(200, JSON.generate(issuer: issuer))).discover }

      assert_equal 'bad_response', error.code
      assert_includes error.message, base
    end
    ['{}', '{"issuer":null}', '{"issuer":7}'].each do |body|
      assert_equal 'bad_response', assert_raises(TradersPost::OAuthError, body) { oauth(Stub.new(200, body)).discover }.code
    end
    # A trailing slash of the configured address is not part of the address the SDK uses, so the issuer has none either.
    slashed = OAuthApi.new(base_url: "#{base}/", http_client: Stub.new(200, JSON.generate(issuer: base)))

    assert_equal base, slashed.discover.issuer
    assert_equal 'bad_response', assert_raises(TradersPost::OAuthError) { OAuthApi.new(base_url: "#{base}/", http_client: Stub.new(200, JSON.generate(issuer: "#{base}/"))).discover }.code
  end

  def test_every_address_is_https_or_the_machine_you_are_on
    ['https://api.example', 'http://localhost:8080', 'http://127.0.0.1:9', 'http://[::1]:9', 'HTTPS://API.EXAMPLE/'].each do |url|
      OAuthApi.new(base_url: url)
      OAuthApi.new(client_id: 'a', authorization_endpoint: url, token_endpoint: url, registration_endpoint: url)
    end
    ['http://api.example', 'http://localhost.example', 'http://127.0.0.2', 'http://10.0.0.1', 'ftp://api.example', '//api.example', 'api.example',
     'http://notlocalhost', 'http://api.localhost', 'http://app.localhost:8080'].each do |url|
      assert_raises(TradersPost::ConfigurationError, url) { OAuthApi.new(base_url: url) }
      %i[authorization_endpoint token_endpoint registration_endpoint].each do |name|
        assert_raises(TradersPost::ConfigurationError, "#{name} #{url}") { OAuthApi.new(client_id: 'a', name => url) }
      end
    end
  end

  def test_metadata_with_an_insecure_endpoint_is_refused_before_any_call
    stub = Stub.new
    o = oauth(stub, client_id: 'a')
    %i[authorization_endpoint token_endpoint registration_endpoint].each do |name|
      meta = OAuthApi::OAuthMetadata.new(authorization_endpoint: 'https://a.example/authorize', token_endpoint: 'https://a.example/token',
                                    registration_endpoint: 'https://a.example/register', name => 'http://a.example/x')

      assert_raises(TradersPost::ConfigurationError, name.to_s) { o.with_metadata(meta) }
    end
    assert_raises(TradersPost::InvalidArgumentError) { o.protected_resource_at('http://a.example/.well-known/oauth-protected-resource') }
    assert_empty stub.requests
  end

  def test_a_registration_sends_the_documented_keys_and_refuses_basic_before_any_call
    stub = Stub.new(201, '{"client_id":"new-1"}')
    oauth(stub).register(name: 'My app', redirect_uris: ['https://app.example/cb'])

    assert_equal %w[client_name redirect_uris token_endpoint_auth_method], JSON.parse(stub.last.options[:body]).keys.sort
    assert_equal 'none', JSON.parse(stub.last.options[:body])['token_endpoint_auth_method']
    stub.requests.clear
    assert_raises(TradersPost::InvalidArgumentError) { oauth(stub).register(redirect_uris: ['https://a/cb'], client_auth: :client_secret_basic) }
    assert_empty stub.requests
  end

  def test_an_answer_over_the_limit_is_a_bad_response
    error = assert_raises(TradersPost::OAuthError) { oauth(Stub.new(200, "{\"pad\":\"#{'x' * (1 << 20)}\"}")).discover }

    assert_equal 'bad_response', error.code
  end

  # The answers of the token and the registration endpoints hold secrets: no error of a 2xx keeps or repeats them.
  def test_no_error_of_a_2xx_answer_with_tokens_or_a_client_secret_keeps_or_repeats_its_body
    calls = [
      ->(api) { api.exchange(code: 'c', redirect_uri: 'https://a/cb', code_verifier: verifier) },
      ->(api) { api.refresh(refresh_token: 'r1') },
      ->(api) { api.register(redirect_uris: ['https://a/cb']) }
    ]
    answers = ['{"access_token":"hunter2",}', '["hunter2"]', '{"refresh_token":"hunter2","client_secret":"hunter2"}',
               "{\"client_secret\":\"hunter2#{'x' * (1 << 20)}\"}"]
    calls.each do |call|
      answers.each do |answer|
        error = assert_raises(TradersPost::OAuthError) { call.call(oauth(Stub.new(200, answer), client_id: 'app-1')) }

        assert_equal '', error.body
        assert_nil error.cause
        assert_includes error.message, 'The body is left out'
        refute_includes error.full_message(highlight: false), 'hunter2'
      end
    end
    not_bearer = Stub.new(200, '{"access_token":"hunter2","token_type":"mac"}')
    error = assert_raises(TradersPost::OAuthError) { oauth(not_bearer, client_id: 'app-1').refresh(refresh_token: 'r1') }
    assert_includes error.message, 'The body is left out'
  end

  def test_no_redirect_is_followed_and_the_secret_is_never_sent_elsewhere
    target = serve { |_| [200, GOOD_TOKEN] }
    redirecting = serve { |_| [307, '', { 'Location' => "http://127.0.0.1:#{target.port}/oauth/token" }] }
    error = assert_raises(TradersPost::OAuthError) do
      OAuthApi.new(client_id: 'app-1', client_secret: 'topsecret', base_url: "http://127.0.0.1:#{redirecting.port}").refresh(refresh_token: 'r1')
    end

    assert_equal 'bad_response', error.code
    assert_equal 307, error.status
    assert_empty target.requests
    refute_empty redirecting.requests
  ensure
    [target, redirecting].compact.each(&:close)
  end

  def test_a_real_request_carries_no_bearer_token_and_the_form_content_type
    server = serve { |_| [200, GOOD_TOKEN] }
    OAuthApi.new(client_id: 'app-1', base_url: "http://127.0.0.1:#{server.port}").refresh(refresh_token: 'r1')
    head, body = server.requests.first.split("\r\n\r\n", 2)

    refute_match(/^authorization:/i, head)
    assert_match(%r{^content-type: application/x-www-form-urlencoded}i, head)
    assert_match(%r{^user-agent: traderspost-ruby/}i, head)
    assert_includes body, 'grant_type=refresh_token'
  ensure
    server&.close
  end

  def test_a_connection_failure_is_the_clients_error_not_an_oauth_error
    error = assert_raises(TradersPost::ConnectionError) { OAuthApi.new(client_id: 'app-1', base_url: 'http://127.0.0.1:1').discover }

    refute_kind_of TradersPost::OAuthError, error
    stub = Stub.new(0, '')
    stub.return_code = :operation_timedout
    assert_raises(TradersPost::TimeoutError) { oauth(stub).discover }
  end

  def test_the_arguments_of_an_exchange_and_a_refresh_are_checked_before_anything_is_sent
    stub = Stub.new
    o = oauth(stub, client_id: 'app-1')

    assert_raises(TradersPost::InvalidArgumentError) { o.exchange(code: '', redirect_uri: 'https://a/cb', code_verifier: verifier) }
    assert_raises(TradersPost::InvalidArgumentError) { o.exchange(code: 'c', redirect_uri: 'https://a/cb', code_verifier: 'short') }
    assert_raises(TradersPost::InvalidArgumentError) { o.exchange(code: 'c', redirect_uri: 'https://a/cb', code_verifier: "#{verifier}\n") }
    assert_raises(TradersPost::InvalidArgumentError) { o.refresh(refresh_token: '') }
    assert_empty stub.requests
  end

  def test_the_configuration_is_checked_when_the_helpers_are_made
    assert_raises(TradersPost::ConfigurationError) { OAuthApi.new(base_url: 'api.example') }
    assert_raises(TradersPost::ConfigurationError) { OAuthApi.new(client_id: 'a', client_auth: :client_secret_basic) }
    assert_raises(TradersPost::ConfigurationError) { OAuthApi.new(client_id: 'a', client_auth: :private_key_jwt) }
    assert_raises(TradersPost::ConfigurationError) { OAuthApi.new(client_id: 'a', http_client: 1) }
    stub = Stub.new
    oauth(stub, client_id: 'a', client_secret: 's').refresh(refresh_token: 'r')

    assert_equal 's', stub.form['client_secret'], 'a secret means client_secret_post'
  end

  def test_discovery_and_registration_read_and_send_what_the_standards_say
    meta_json = '{"issuer":"http://127.0.0.1:9","authorization_endpoint":"https://app.example/oauth/authorize","token_endpoint":"https://api.example/oauth/token",' \
                '"registration_endpoint":"https://api.example/oauth/register","scopes_supported":["read:account"],' \
                '"authorization_response_iss_parameter_supported":true,"client_id_metadata_document_supported":true}'
    stub = Stub.new(200, meta_json)
    o = oauth(stub)
    meta = o.discover

    assert_equal 'http://127.0.0.1:9/.well-known/oauth-authorization-server', stub.last.base_url
    assert_equal 'http://127.0.0.1:9', meta.issuer
    assert meta.authorization_response_iss_parameter_supported
    assert meta.client_id_metadata_document_supported
    assert_equal ['read:account'], meta.scopes_supported
    assert_nil stub.header('Authorization')

    stub.status = 201
    stub.reply = '{"client_id":"new-1","client_secret":"s3","client_secret_expires_at":0,"redirect_uris":["https://app.example/cb"],"token_endpoint_auth_method":"client_secret_post"}'
    registered = o.register(name: 'My app', redirect_uris: ['https://app.example/cb'], client_auth: :client_secret_post)

    assert_equal 'new-1', registered.client_id
    assert_equal 's3', registered.client_secret
    refute_includes registered.inspect, 's3'
    refute_includes registered.to_s, 's3'
    assert_equal :post, stub.last.options[:method]
    assert_equal 'http://127.0.0.1:9/oauth/register', stub.last.base_url
    assert_equal 'application/json', stub.header('Content-Type')
    assert_equal({ 'redirect_uris' => ['https://app.example/cb'], 'token_endpoint_auth_method' => 'client_secret_post', 'client_name' => 'My app' },
                 JSON.parse(stub.last.options[:body]))
    assert_raises(TradersPost::InvalidArgumentError) { o.register(redirect_uris: []) }
    assert_raises(TradersPost::InvalidArgumentError) { o.register(redirect_uris: ['https://a/cb'], client_auth: :client_secret_basic) }
  end

  def test_the_protected_resource_is_read_from_the_default_address_or_the_one_a_challenge_names
    stub = Stub.new(200, '{"resource":"https://api.example/","authorization_servers":["https://api.example"],"bearer_methods_supported":["header"]}')
    o = oauth(stub)

    assert_equal ['https://api.example'], o.protected_resource.authorization_servers
    assert_equal 'http://127.0.0.1:9/.well-known/oauth-protected-resource', stub.last.base_url
    named = OAuthApi.resource_metadata_url('Bearer realm="api", error="invalid_token", resource_metadata="http://127.0.0.1:9/custom"')

    assert_equal 'http://127.0.0.1:9/custom', named
    o.protected_resource_at(named)

    assert_equal 'http://127.0.0.1:9/custom', stub.last.base_url
    assert_nil OAuthApi.resource_metadata_url('Bearer realm="api"')
    # a header of a foreign server may hold bytes that are no UTF-8
    assert_equal 'http://127.0.0.1:9/custom', OAuthApi.resource_metadata_url("Bearer realm=\"\xC9\", resource_metadata=\"http://127.0.0.1:9/custom\"")
  end

  def test_a_client_metadata_document_is_validated_and_written_as_a_public_app
    document = OAuthApi::ClientMetadataDocument.new(client_id: 'https://app.example/oauth/client.json', client_name: 'My app', redirect_uris: ['https://app.example/cb'],
                                                    client_uri: '', logo_uri: '')
    decoded = JSON.parse(document.to_json)

    refute decoded.key?('client_uri')
    refute decoded.key?('logo_uri')
    full = JSON.parse(OAuthApi::ClientMetadataDocument.new(client_id: 'https://app.example/c.json', client_name: 'x', redirect_uris: ['https://a/cb'],
                                                           client_uri: 'https://app.example', logo_uri: 'https://app.example/l.png').to_json)

    assert_equal 'https://app.example', full['client_uri']
    assert_equal 'https://app.example/l.png', full['logo_uri']

    assert_equal 'https://app.example/oauth/client.json', decoded['client_id']
    assert_equal 'none', decoded['token_endpoint_auth_method']
    assert_equal %w[authorization_code refresh_token], decoded['grant_types']
    assert_equal ['code'], decoded['response_types']
    assert_equal 'My app', decoded['client_name']
    good = { client_id: 'https://app.example/c.json', client_name: 'x', redirect_uris: ['https://a/cb'] }
    [{ client_id: 'http://app.example/c.json' }, { client_id: 'https://app.example' }, { client_id: 'https://app.example/c.json#frag' },
     { client_id: 'https://app.example/c.json#' }, { client_id: 'https://app.example/c#x.json' },
     { client_name: '' }, { redirect_uris: [] }, { redirect_uris: Array.new(21, 'https://a/cb') }].each do |change|
      assert_raises(TradersPost::InvalidArgumentError, change.inspect) { OAuthApi::ClientMetadataDocument.new(**good, **change).to_json }
    end
  end

  def test_pp_does_not_print_the_tokens_or_the_verifier
    require 'pp'
    set = OAuthApi::TokenSet.new(access_token: 'secret-access', refresh_token: 'secret-refresh', scopes: %w[read:account])
    request = OAuthApi::AuthorizationRequest.new(url: 'https://x', state: 's', code_verifier: 'secret-verifier')

    [set, request].each do |object|
      %w[secret-access secret-refresh secret-verifier].each { |text| refute_includes object.pretty_inspect, text }
    end
  end

  def test_an_endpoint_the_server_did_not_announce_falls_back_to_the_default
    meta = OAuthApi::OAuthMetadata.new(issuer: 'x', authorization_endpoint: 'https://app.example/oauth/authorize', token_endpoint: '', registration_endpoint: '')
    o = OAuthApi.new(client_id: 'a').with_metadata(meta)

    assert_nil o.instance_variable_get(:@token_endpoint)
    assert_nil o.instance_variable_get(:@registration_endpoint)
  end

  def test_the_tokens_and_the_secret_are_not_in_the_text_of_the_objects
    require 'pp'
    set = OAuthApi::TokenSet.new(access_token: 'secret-access', refresh_token: 'secret-refresh', scopes: %w[read:account])
    request = OAuthApi::AuthorizationRequest.new(url: 'https://x', state: 's', code_verifier: 'secret-verifier')
    registered = OAuthApi::RegisteredClient.new(client_id: 'c1', client_secret: 'secret-client', client_name: 'x')
    o = OAuthApi.new(client_id: 'a', client_secret: 'hunter2', client_auth: :client_secret_basic)
    errors = [TradersPost::OAuthError.new(code: 'invalid_grant', description: 'bad', status: 400)]
    errors << assert_raises(TradersPost::OAuthError) { oauth(Stub.new(400, '{"error":"invalid_grant"}'), client_id: 'a', client_secret: 'hunter2').refresh(refresh_token: 'secret-refresh') }

    ([set, request, registered, o] + errors).each do |object|
      %w[secret-access secret-refresh secret-verifier secret-client hunter2].each do |text|
        [object.inspect, object.to_s, object.pretty_inspect, "#{object}"].each { |printed| refute_includes printed, text, object.class.name }
      end
    end
    refute_includes errors.last.full_message, 'secret-refresh'
    json = JSON.generate([set, request, registered, o])
    %w[secret-access secret-refresh secret-verifier secret-client hunter2].each { |text| refute_includes json, text }
  end

  # ActiveSupport gives every Struct an `as_json` of all its members, which `to_json`, `render json:` and JSON log lines use.
  def test_the_tokens_and_the_secret_are_not_in_as_json_either
    objects = [
      OAuthApi::TokenSet.new(access_token: 'secret-access', refresh_token: 'secret-refresh'),
      OAuthApi::AuthorizationRequest.new(url: 'https://x', state: 's', code_verifier: 'secret-verifier'),
      OAuthApi::RegisteredClient.new(client_id: 'c1', client_secret: 'secret-client'),
      OAuthApi.new(client_id: 'a', client_secret: 'hunter2')
    ]

    objects.each do |object|
      text = JSON.generate([object.as_json, object]) + object.to_json
      %w[secret-access secret-refresh secret-verifier secret-client hunter2].each { |secret| refute_includes text, secret, object.class.name }
    end
  end

  def test_a_client_metadata_document_is_the_same_document_as_json
    document = OAuthApi::ClientMetadataDocument.new(client_id: 'https://app.example/client.json', client_name: 'x', redirect_uris: ['https://app.example/cb'])

    assert_equal JSON.parse(document.to_json), JSON.parse(JSON.generate(document.as_json))
  end

  def test_a_rebuilt_token_set_knows_when_it_expires
    assert OAuthApi::TokenSet.new(access_token: 'a', expires_at: Time.now - 1).expired?
    refute OAuthApi::TokenSet.new(access_token: 'a', expires_at: Time.now + 3600).expired?
    assert OAuthApi::TokenSet.new(access_token: 'a', expires_at: Time.now + 30).expired?(60)
    refute OAuthApi::TokenSet.new(access_token: 'a').expired?(60)
  end

  def test_the_main_clients_retry_after_is_cut_too
    wait = lambda do |value|
      http = ->(_) { Typhoeus::Response.new(mock: true, code: 429, headers: { 'Retry-After' => value }, body: '{}') }
      assert_raises(TradersPost::RateLimitError) { TradersPost::Client.new('t', http_client: http).strategies.get('1') }.retry_after
    end

    assert_equal 315_360_000.0, wait.call('1e30')
    assert_nil wait.call('-3')
    assert_equal 4.0, wait.call('4')
  end

  # The shared behaviour tables of the vectors file: every case is read from it, none is copied here, so the SDKs cannot drift.
  def table_cases(name)
    VECTORS.fetch(name).fetch('cases')
  end


  def token_answer(body)
    set = oauth(Stub.new(200, JSON.generate(body)), client_id: 'app-1').exchange(code: 'c', redirect_uri: 'https://a/cb', code_verifier: verifier)
    [set, Time.now]
  end

  def test_the_addresses_table_decides_the_base_url_the_endpoints_and_the_protected_resource
    table_cases('addresses').each do |c|
      name = "addresses: #{c['name']}"
      url = c['url']
      userinfo = url[%r{\A[a-z]+://([^/?#]*)@}i, 1]
      builds = {
        'base url' => -> { OAuthApi.new(base_url: url) },
        'token endpoint' => -> { OAuthApi.new(token_endpoint: url) },
        'authorization endpoint' => -> { OAuthApi.new(authorization_endpoint: url) },
        'registration endpoint' => -> { OAuthApi.new(registration_endpoint: url) }
      }
      builds.each do |where, build|
        if c['ok']
          build.call
        else
          error = assert_raises(TradersPost::ConfigurationError, "#{name} (#{where})") { build.call }
          refute_includes error.message, 'pw', "#{name} (#{where})"
          refute_includes error.message, userinfo, "#{name} (#{where})" unless userinfo.nil?
        end
      end
      stub = Stub.new(200, '{}')
      if c['ok']
        oauth(stub).protected_resource_at(url)
        assert_equal url, stub.last.base_url, name
      else
        error = assert_raises(TradersPost::InvalidArgumentError, "#{name} (protected_resource_at)") { oauth(stub).protected_resource_at(url) }
        refute_includes error.message, 'pw', name
        refute_includes error.message, userinfo, name unless userinfo.nil?
        assert_empty stub.requests, name
      end
    end
  end

  def test_the_lifetimes_table_decides_the_expiry_of_a_token
    cap = VECTORS['capSeconds']
    table_cases('lifetimes').each do |c|
      body = { 'access_token' => 'at' }
      body['expires_in'] = c['expiresIn'] unless c['absent']
      set, now = token_answer(body)
      name = "lifetimes: #{c['name']}"
      case (want = c['expect'])
      when 'none'
        assert_nil set.expires_at, name
        refute set.expired?(Float::INFINITY), name
        refute set.expired?(10**12), name
      when 'now'
        assert set.expired?, name
        assert_in_delta now.to_f, set.expires_at.to_f, 2, name
      else
        seconds = want == 'capped' ? cap : want
        assert_equal 315_360_000, cap
        assert_in_delta now.to_f + seconds, set.expires_at.to_f, 2, name
        refute set.expired?(0), name
        assert set.expired?(seconds + 100), name
      end
    end
  end

  def test_the_retry_after_table_decides_the_wait_of_the_oauth_helpers_and_of_the_main_client
    table_cases('retryAfter').each do |c|
      want = case c['expect']
             when 'none' then nil
             when 'capped' then VECTORS['capSeconds'].to_f
             else c['expect'].to_f
             end
      stub = Stub.new(429, '{"error":"temporarily_unavailable"}')
      stub.headers = { 'Retry-After' => c['header'] }
      error = assert_raises(TradersPost::OAuthError, c['name']) { oauth(stub, client_id: 'app-1').refresh(refresh_token: 'r1') }
      assert_equal 429, error.status, c['name']
      want.nil? ? assert_nil(error.retry_after, "oauth: #{c['name']}") : assert_equal(want, error.retry_after, "oauth: #{c['name']}")

      http = ->(_) { Typhoeus::Response.new(mock: true, code: 429, headers: { 'Retry-After' => c['header'] }, body: '{}') }
      main = assert_raises(TradersPost::RateLimitError, c['name']) { TradersPost::Client.new('t', http_client: http).strategies.get('1') }
      want.nil? ? assert_nil(main.retry_after, "client: #{c['name']}") : assert_equal(want, main.retry_after, "client: #{c['name']}")
    end
  end

  def test_the_tokens_table_decides_what_a_token_answer_gives
    table_cases('tokens').each do |c|
      name = "tokens: #{c['name']}"
      stub = Stub.new(200, JSON.generate(c['body']))
      if c['failure']
        error = assert_raises(TradersPost::OAuthError, name) { oauth(stub, client_id: 'app-1').exchange(code: 'c', redirect_uri: 'https://a/cb', code_verifier: verifier) }
        assert_equal c['failure'], error.code, name
        next
      end
      want = c['expect']
      set = oauth(stub, client_id: 'app-1').exchange(code: 'c', redirect_uri: 'https://a/cb', code_verifier: verifier)
      assert_equal want['accessToken'], set.access_token, name
      assert_equal want['tokenType'], set.token_type, name
      want['refreshToken'].nil? ? assert_nil(set.refresh_token, name) : assert_equal(want['refreshToken'], set.refresh_token, name)
      assert_equal want['scopes'], set.scopes, name
      want['expires'] == 'set' ? refute_nil(set.expires_at, name) : assert_nil(set.expires_at, name)
    end
  end

  def test_the_registrations_table_decides_what_a_registration_answer_gives
    table_cases('registrations').each do |c|
      name = "registrations: #{c['name']}"
      stub = Stub.new(201, JSON.generate(c['body']))
      register = -> { oauth(stub).register(redirect_uris: ['https://a.example.test/cb']) }
      if c['failure']
        assert_equal c['failure'], assert_raises(TradersPost::OAuthError, name) { register.call }.code, name
        next
      end
      client = register.call
      assert_equal c['expect']['clientId'], client.client_id, name
      c['expect']['clientSecret'].nil? ? assert_nil(client.client_secret, name) : assert_equal(c['expect']['clientSecret'], client.client_secret, name)
    end
  end

  def test_the_client_metadata_table_decides_which_documents_are_written
    table_cases('clientMetadata').each do |c|
      name = "clientMetadata: #{c['name']}"
      document = OAuthApi::ClientMetadataDocument.new(client_id: c['clientId'], client_name: c['clientName'], redirect_uris: c['redirectUris'])
      if c['ok']
        parsed = JSON.parse(document.to_json)
        assert_equal c['clientId'], parsed['client_id'], name
        assert_equal c['redirectUris'], parsed['redirect_uris'], name
      else
        assert_raises(TradersPost::InvalidArgumentError, name) { document.to_json }
      end
    end
  end

  def test_the_public_names_of_the_manifest_exist
    api = VECTORS['api']
    ruby = ->(entry) { entry['ruby'] }
    owners = { 'tokenSet.expired' => OAuthApi::TokenSet, 'clientMetadataDocumentJson' => OAuthApi::ClientMetadataDocument, 'defaultScopes' => TradersPost::Scope }
    api['operations'].each do |key, entry|
      next if ruby.call(entry).nil?

      owner = owners.fetch(key, OAuthApi)
      name = ruby.call(entry)
      if key == 'construct'
        assert_equal OAuthApi, TradersPost.const_get(name), key
      else
        assert owner.respond_to?(name) || owner.method_defined?(name), "#{key}: #{owner}.#{name}"
      end
    end
    api['types'].each do |key, entry|
      next if ruby.call(entry).nil?

      assert_kind_of Module, ruby.call(entry).split('::').inject(TradersPost) { |scope, part| scope.const_get(part, false) }, key
    end
    api['errorCodes'].each do |code|
      assert_equal code, TradersPost::OAuthError.const_get(ruby.call(api['errorCodeNames'].fetch(code)), false), code
    end
    assert_equal api['errorCodes'].sort, api['errorCodeNames'].keys.sort
    api['errorFields'].each_value do |entry|
      assert_includes TradersPost::OAuthError.public_instance_methods, ruby.call(entry).to_sym unless ruby.call(entry).nil?
    end
    { 'tokenSetFields' => OAuthApi::TokenSet, 'authorizationRequestFields' => OAuthApi::AuthorizationRequest, 'registeredClientFields' => OAuthApi::RegisteredClient }.each do |table, type|
      api[table].each do |key, entry|
        assert_includes type.members, ruby.call(entry).to_sym, "#{table}.#{key}" unless ruby.call(entry).nil?
      end
    end
    api['scopes'].each do |value, entry|
      next if ruby.call(entry).nil?

      if value == 'defaults'
        assert_equal VECTORS['defaultScopes'], TradersPost::Scope.public_send(ruby.call(entry))
      else
        assert_equal value, TradersPost::Scope.const_get(ruby.call(entry), false), value
      end
    end
  end

  def test_a_repeated_state_issuer_or_code_is_refused_whatever_the_values_and_the_error_may_repeat
    base = 'https://a.example/cb'
    {
      "#{base}?code=c&state=s&state=s&iss=i" => 'state_mismatch',
      "#{base}?code=c&state=s&state=x&iss=i" => 'state_mismatch',
      "#{base}?code=c&state=s&iss=i&iss=i" => 'issuer_mismatch',
      "#{base}?code=c&code=c&state=s&iss=i" => 'missing_code'
    }.each do |url, want|
      assert_equal want, assert_raises(TradersPost::OAuthError, url) { OAuthApi.parse_callback(url, state: 's', issuer: 'i') }.code, url
    end
    assert_equal 'access_denied', assert_raises(TradersPost::OAuthError) { OAuthApi.parse_callback("#{base}?error=access_denied&error=x&state=s&iss=i", state: 's', issuer: 'i') }.code
  end

  def test_the_persons_refusal_is_read_even_when_the_rest_of_the_address_is_not_clean
    ['https://a.example/cb?error=access_denied&error_description=%zz&state=s&iss=i',
     'https://a.example/cb?error=access_denied&error_description=caf%C3%A9%&state=s&iss=i',
     'https://a.example/cb?error=access_denied&error_description=%FF%FE&state=s&iss=i',
     "https://a.example/cbé?error=access_denied&state=s&iss=i",
     "https://a.example/cb?error=access_denied&note=é x&state=s&iss=i#frag"].each do |url|
      error = assert_raises(TradersPost::OAuthError, url) { OAuthApi.parse_callback(url, state: 's', issuer: 'i') }

      assert_equal 'access_denied', error.code, url
    end
    error = assert_raises(TradersPost::OAuthError) do
      OAuthApi.parse_callback('https://a.example/cb?error=access_denied&error_description=a+b%20c&state=s&iss=i', state: 's', issuer: 'i')
    end

    assert_equal 'a b c', error.description
  end

  def test_an_opaque_custom_scheme_redirect_is_read
    assert_equal 'abc', OAuthApi.parse_callback('com.example.app:oauth2?code=abc&state=s&iss=i', state: 's', issuer: 'i')
    assert_equal 'abc', OAuthApi.parse_callback('com.example.app:/oauth2?code=abc&state=s&iss=i', state: 's', issuer: 'i')
  end

  def test_no_address_shows_user_information_and_none_with_control_characters_is_taken
    ['https://user:pw@api.example', 'https://user@api.example', 'https://api.example\\@evil.example', "https://api.example/\n", 'https://api.example/ x',
     "https://api.example/\u0000", "https://api.example/\u007f", "http://evil.example\\@localhost/oauth/token", " https://api.example", "https://api.example\t"].each do |url|
      error = assert_raises(TradersPost::ConfigurationError, url.inspect) { OAuthApi.new(base_url: url) }

      refute_includes error.message, 'pw'
      %i[authorization_endpoint token_endpoint registration_endpoint].each do |name|
        assert_raises(TradersPost::ConfigurationError, "#{name} #{url.inspect}") { OAuthApi.new(client_id: 'a', name => url) }
      end
      assert_raises(TradersPost::InvalidArgumentError, url.inspect) { OAuthApi.new.protected_resource_at(url) }
    end
  end

  def test_an_error_text_never_carries_the_credentials_of_an_address
    stub = Stub.new(500, 'x')
    error = assert_raises(TradersPost::OAuthError) { oauth(stub).discover }

    refute_includes error.message, '127.0.0.1:9/'
    %w[user:pw@ pw].each { |text| refute_includes error.message, text }
  end

  def test_the_timeout_is_a_finite_positive_number_cut_at_an_hour
    [0, -1, Float::NAN, Float::INFINITY, -Float::INFINITY, nil, '5', 0.0].each do |timeout|
      assert_raises(TradersPost::ConfigurationError, timeout.inspect) { OAuthApi.new(timeout: timeout) }
    end
    stub = Stub.new
    OAuthApi.new(client_id: 'a', base_url: 'http://127.0.0.1:9', http_client: stub, timeout: 10**9).refresh(refresh_token: 'r')

    assert_equal 3600, stub.last.options[:timeout]
    OAuthApi.new(client_id: 'a', base_url: 'http://127.0.0.1:9', http_client: stub, timeout: 2.5).refresh(refresh_token: 'r')

    assert_equal 2.5, stub.last.options[:timeout]
  end

  def test_a_huge_margin_does_not_overflow_and_the_text_of_a_frozen_time_works
    soon = OAuthApi::TokenSet.new(access_token: 'a', expires_at: Time.now + 3600)

    assert soon.expired?(Float::INFINITY)
    assert soon.expired?(10**30)
    refute soon.expired?(-Float::INFINITY)
    refute soon.expired?(-(10**30))
    refute OAuthApi::TokenSet.new(access_token: 'a').expired?(Float::INFINITY)
    frozen = Time.at(1_700_000_000, in: '+02:00').freeze
    set = OAuthApi::TokenSet.new(access_token: 'secret', scopes: %w[read:account], expires_at: frozen)

    assert_includes set.inspect, '2023-11-14T22:13:20Z'
    assert_equal set.inspect, set.to_s
    assert_equal 7200, frozen.utc_offset, 'the time of the caller is left alone'
    require 'pp'
    refute_includes set.pretty_inspect, 'secret'
  end

  def test_a_token_set_rebuilt_from_what_the_app_stored_refreshes
    stub = Stub.new
    o = oauth(stub, client_id: 'app-1')
    first = o.refresh(refresh_token: 'r1')
    stored = JSON.generate(access_token: first.access_token, refresh_token: first.refresh_token, expires_at: first.expires_at.to_f, scopes: first.scopes)
    data = JSON.parse(stored)
    rebuilt = OAuthApi::TokenSet.new(access_token: data['access_token'], refresh_token: data['refresh_token'], scopes: data['scopes'],
                                     expires_at: Time.at(data['expires_at']))

    assert_equal first.access_token, rebuilt.access_token
    assert_in_delta first.expires_at, rebuilt.expires_at, 0.001
    refute rebuilt.expired?
    assert_equal 'r2', o.refresh(refresh_token: rebuilt.refresh_token).refresh_token
    assert_equal 'r2', stub.form['refresh_token'], 'the refresh token sent is the one that was stored'
  end

  def test_a_refresh_or_an_exchange_without_its_token_or_code_is_refused_before_anything_is_sent
    stub = Stub.new
    o = oauth(stub, client_id: 'app-1')
    [nil, ''].each do |missing|
      assert_raises(TradersPost::InvalidArgumentError) { o.refresh(refresh_token: missing) }
      assert_raises(TradersPost::InvalidArgumentError) { o.exchange(code: missing, redirect_uri: 'https://a/cb', code_verifier: verifier) }
    end
    assert_empty stub.requests
  end

  def test_a_client_metadata_document_is_held_to_the_rules_of_the_server
    good = { client_id: 'https://app.example/c.json', client_name: 'x', redirect_uris: ['https://a.example/cb'] }
    document = ->(**change) { OAuthApi::ClientMetadataDocument.new(**good, **change) }
    [
      { client_id: 'https://app.example/c.json?x=1' }, { client_id: 'https://user@app.example/c.json' }, { client_id: 'https://user:pw@app.example/c.json' },
      { client_id: 'https://app.example/a/./c.json' }, { client_id: 'https://app.example/a/../c.json' }, { client_id: 'https://app.example/a/%2e%2e/c.json' },
      { client_id: "https://app.example/#{'a' * 81}" }, { client_id: 'https://app.example/c.json\\x' }, { client_id: 'https://app.example/c j.json' },
      { client_name: 'n' * 101 }, { client_name: ' ' },
      { redirect_uris: ['http://app.example/cb'] }, { redirect_uris: ['http://localhost.example/cb'] }, { redirect_uris: ['javascript://x/%0Aalert(1)'] },
      { redirect_uris: ['ftp://a.example/cb'] }, { redirect_uris: ['https://a.example/cb#frag'] }, { redirect_uris: ['https://u:p@a.example/cb'] },
      { redirect_uris: ['/cb'] }, { redirect_uris: ['mailto:a@b.example'] }, { redirect_uris: ['app:cb'] }, { redirect_uris: ['com.x:'] },
      { redirect_uris: [''] }, { redirect_uris: [7] }, { redirect_uris: ["https://a.example/#{'a' * 2048}"] }
    ].each do |change|
      assert_raises(TradersPost::InvalidArgumentError, change.inspect[0, 120]) { document.call(**change).to_json }
    end
    ['https://localhost:3000/cb', 'http://localhost:3000/cb', 'http://127.0.0.1/cb', 'http://[::1]:8080/cb', 'com.example.app:/oauth2redirect',
     'com.example.app:oauth2redirect', 'com.example.app://cb', 'https://a.example/cb?x=1'].each do |uri|
      JSON.parse(document.call(redirect_uris: [uri]).to_json)
    end
    JSON.parse(document.call(client_id: "https://app.example/#{'a' * 80}", client_name: 'n' * 100).to_json)
  end

  def test_a_registration_answer_with_odd_secondary_fields_keeps_the_one_time_secret
    reply = JSON.generate(client_id: 'new-1', client_secret: 'one-time', client_id_issued_at: 1.5e9, client_secret_expires_at: 'never', client_name: 7,
                          redirect_uris: { a: 1 }, grant_types: [1, 'authorization_code'], response_types: 'code', token_endpoint_auth_method: [])
    client = oauth(Stub.new(201, reply)).register(redirect_uris: ['https://a.example/cb'], client_auth: :client_secret_post)

    assert_equal 'new-1', client.client_id
    assert_equal 'one-time', client.client_secret
    assert_nil client.client_id_issued_at
    assert_nil client.client_secret_expires_at
    assert_nil client.client_name
    assert_equal [], client.redirect_uris
    assert_equal ['authorization_code'], client.grant_types
    assert_equal [], client.response_types
    assert_nil client.token_endpoint_auth_method
    full = oauth(Stub.new(201, JSON.generate(client_id: 'n', client_id_issued_at: 5, client_secret_expires_at: 0, client_name: 'x'))).register(redirect_uris: ['https://a/cb'])

    assert_equal 5, full.client_id_issued_at
    assert_equal 0, full.client_secret_expires_at
  end

  def test_discovery_reads_odd_fields_as_absent
    meta = oauth(Stub.new(200, JSON.generate(issuer: 'http://127.0.0.1:9', token_endpoint: 7, authorization_endpoint: ['x'], scopes_supported: { a: 1 }))).discover

    assert_equal '', meta.token_endpoint
    assert_equal '', meta.authorization_endpoint
    assert_equal [], meta.scopes_supported
  end

  def test_metadata_with_a_blank_endpoint_keeps_the_endpoint_that_was_set
    base = OAuthApi.new(client_id: 'a', authorization_endpoint: 'https://a.example/authorize', token_endpoint: 'https://a.example/token',
                        registration_endpoint: 'https://a.example/register')
    kept = base.with_metadata(OAuthApi::OAuthMetadata.new(issuer: 'x', authorization_endpoint: '', token_endpoint: nil, registration_endpoint: ''))

    assert_equal 'https://a.example/authorize', kept.instance_variable_get(:@authorization_endpoint)
    assert_equal 'https://a.example/token', kept.instance_variable_get(:@token_endpoint)
    assert_equal 'https://a.example/register', kept.instance_variable_get(:@registration_endpoint)
    replaced = base.with_metadata(OAuthApi::OAuthMetadata.new(issuer: 'x', token_endpoint: 'https://b.example/token'))

    assert_equal 'https://b.example/token', replaced.instance_variable_get(:@token_endpoint)
    assert_equal 'https://a.example/authorize', replaced.instance_variable_get(:@authorization_endpoint)
  end

  def test_an_oversize_answer_is_a_bad_response_and_no_error_chains_the_body
    stub = Stub.new(200, %({"access_token":"#{'x' * (1 << 20)}"}))
    error = assert_raises(TradersPost::OAuthError) { oauth(stub, client_id: 'a').refresh(refresh_token: 'r') }

    assert_equal 'bad_response', error.code
    stub = Stub.new(0, '')
    stub.return_code = :couldnt_connect
    error = assert_raises(TradersPost::ConnectionError) { oauth(stub, client_id: 'a', client_secret: 'hunter2').refresh(refresh_token: 'secret-refresh') }
    chain = [error, error.cause].compact

    chain.each { |e| %w[hunter2 secret-refresh].each { |text| refute_includes e.full_message, text } }
  end

  # A loopback HTTP server: the block answers a request (its text) with [status, body, headers]. It keeps the requests it saw.
  Server = Struct.new(:socket, :requests, :thread) do
    def port
      socket.addr[1]
    end

    def close
      thread.kill
      socket.close
    end
  end

  def serve(&reply)
    socket = TCPServer.new('127.0.0.1', 0)
    requests = []
    thread = Thread.new do
      loop do
        client = socket.accept
        text = +''
        text << client.readpartial(65_536) until text.include?("\r\n\r\n") && complete?(text)
        requests << text
        status, body, headers = reply.call(text)
        extra = (headers || {}).map { |name, value| "#{name}: #{value}\r\n" }.join
        client.write("HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\nContent-Length: #{body.bytesize}\r\nConnection: close\r\n#{extra}\r\n#{body}")
        client.close
      end
    end
    Server.new(socket, requests, thread)
  end

  def complete?(text)
    head, body = text.split("\r\n\r\n", 2)
    length = head[/^content-length: (\d+)/i, 1].to_i
    body.to_s.bytesize >= length
  end

  # --- a whole answer whose connection then breaks: the tokens were issued, and are issued once ---

  WHOLE = {
    refresh: ['{"access_token":"a1","token_type":"Bearer","refresh_token":"r2","expires_in":3600}', ->(oauth) { oauth.refresh(refresh_token: 'r1').refresh_token }, 'r2'],
    exchange: ['{"access_token":"a1","token_type":"Bearer","refresh_token":"r2","expires_in":3600}', ->(oauth) { oauth.exchange(code: 'c', redirect_uri: 'https://app.example/cb', code_verifier: 'v' * 43).refresh_token }, 'r2'],
    register: ['{"client_id":"app-1","client_secret":"s3cret","token_endpoint_auth_method":"client_secret_post"}', ->(oauth) { oauth.register(redirect_uris: ['https://app.example/cb']).client_secret }, 's3cret'],
  }.freeze

  # Runs `call` against a server that sends `body` in an answer that says more is to come, and then breaks the connection. It breaks
  # once the client has `delivered` bytes, so that a reset cannot overtake them; `:stall` never does, and the time runs out.
  def broken_off(call, body, how, status: 200, delivered: body.bytesize)
    server = TCPServer.new('127.0.0.1', 0)
    arrived = Queue.new
    api = Thread.new do
      socket = server.accept
      socket.readpartial(65_536)
      head = "HTTP/1.1 #{status} X\r\nContent-Type: application/json\r\n"
      socket.write(how.start_with?('chunked') ? "#{head}Transfer-Encoding: chunked\r\n\r\n#{body.empty? ? '' : "#{body.bytesize.to_s(16)}\r\n#{body}\r\n"}" : "#{head}Content-Length: #{body.bytesize + 9}\r\n\r\n#{body}")
      arrived.pop
      socket.setsockopt(Socket::SOL_SOCKET, Socket::SO_LINGER, [1, 0].pack('ii')) if how.end_with?('RST')
      socket.close unless how.end_with?('stall')
      sleep if how.end_with?('stall')
    end
    watched = lambda do |request|
      size = 0
      request.on_body { |chunk| arrived << true if (size += chunk.bytesize) == delivered }
      arrived << true if delivered.zero?
      request.run
    end
    call.call(TradersPost::OAuth.new(client_id: 'c', base_url: "http://127.0.0.1:#{server.addr[1]}", http_client: watched, timeout: how.end_with?('stall') ? 0.3 : 5))
  ensure
    api&.kill
    server&.close
  end

  def test_a_whole_answer_is_kept_when_the_connection_breaks_right_after_it
    WHOLE.each do |name, (body, call, secret)|
      ['chunked FIN', 'chunked RST', 'length FIN', 'length RST', 'length stall'].each do |how|
        assert_equal secret, broken_off(call, body, how), "#{name}, #{how}"
      end
    end
  end

  def test_an_answer_cut_anywhere_inside_is_never_taken_for_a_whole_one
    WHOLE.each do |name, (body, call, _)|
      (0...body.bytesize).each do |size|
        ['chunked FIN', 'length RST'].each do |how|
          assert_raises(TradersPost::ConnectionError, "#{name} cut at #{size}, #{how}") { broken_off(call, body.byteslice(0, size), how) }
        end
      end
    end
  end

  def test_a_refusal_whose_connection_breaks_is_still_no_answer
    body, call, = WHOLE[:refresh]
    assert_raises(TradersPost::ConnectionError) { broken_off(call, body, 'length FIN', status: 400) }
  end

  # --- one POST, one delivery: a code and a refresh token work once ---

  # Answers a GET and keeps the connection; reads each POST and, the first time, closes without an answer. libcurl would send a POST
  # again by itself when a connection it reused dies.
  def test_an_oauth_post_is_never_sent_twice_by_a_reused_connection
    server = TCPServer.new('127.0.0.1', 0)
    posts = []
    api = Thread.new do
      loop do
        Thread.new(server.accept) do |socket|
          while (line = socket.gets)
            head = line.dup
            head << line while (line = socket.gets) && line != "\r\n"
            length = head[/content-length: (\d+)/i, 1].to_i
            socket.read(length) if length.positive?
            if head.start_with?('POST')
              posts << head.lines.first
              break socket.close
            end
            socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 2\r\n\r\n{}")
          end
        rescue IOError, SystemCallError
          nil
        end
      end
    rescue IOError
      nil
    end
    base = "http://127.0.0.1:#{server.addr[1]}"
    oauth = TradersPost::OAuth.new(base_url: base, client_id: 'app')
    3.times do
      Typhoeus::Request.new("#{base}/warm", method: :get).run
      assert_raises(TradersPost::ConnectionError) { oauth.refresh(refresh_token: 'once') }
    end

    assert_equal 3, posts.size
  ensure
    api&.kill
    server&.close
  end

  # --- the README's token_provider example, run as written ---

  ReadmeTokens = Struct.new(:access_token, :refresh_token, :fresh) do
    def expired?(_margin) = !fresh
  end

  # An OAuth whose refresh says it was entered and then waits for the test; an exception handed to it is raised.
  class GatedOAuth
    attr_reader :sent, :entered, :answers

    def initialize
      @sent = []
      @entered = Queue.new
      @answers = Queue.new
    end

    def refresh(refresh_token:)
      @sent << refresh_token
      @entered << true
      answer = @answers.pop
      raise answer if answer.is_a?(Exception)

      answer
    end
  end

  # The provider of the README, with the test's `tokens`, `oauth` and `save`.
  def readme_provider(oauth, saved)
    readme = File.read(File.join(__dir__, '..', 'README.md'))
    code = readme[/```ruby\n(lock = Mutex\.new.*?)```/m, 1]
    refute_nil code, 'the README has no token_provider example'
    app = Object.new
    app.define_singleton_method(:provider_of) { |token_provider:| token_provider }
    app.define_singleton_method(:save) { |tokens| saved << tokens.refresh_token }
    scope = app.instance_eval { binding }
    scope.local_variable_set(:oauth, oauth)
    scope.local_variable_set(:tokens, ReadmeTokens.new('old-access', 'refresh-1', false))
    scope.eval(code.sub('TradersPost::Client.new(token_provider:', 'provider_of(token_provider:'))
  end

  def renewed = ReadmeTokens.new('new-access', 'refresh-2', true)

  def test_the_readme_provider_keeps_the_new_tokens_when_the_caller_that_started_the_refresh_is_killed
    oauth = GatedOAuth.new
    saved = []
    provider = readme_provider(oauth, saved)
    caller = Thread.new { provider.call }
    oauth.entered.pop
    caller.kill
    caller.join
    oauth.answers << renewed

    assert_equal 'new-access', provider.call
    assert_equal ['refresh-1'], oauth.sent
    assert_equal ['refresh-2'], saved
  end

  def test_the_readme_provider_keeps_the_new_tokens_when_the_caller_times_out
    oauth = GatedOAuth.new
    saved = []
    provider = readme_provider(oauth, saved)

    assert_raises(Timeout::Error) { Timeout.timeout(0.05) { provider.call } }
    oauth.answers << renewed

    assert_equal 'new-access', provider.call
    assert_equal ['refresh-1'], oauth.sent
    assert_equal ['refresh-2'], saved
  end

  # A real program that ends while the refresh is running: Ruby waits for the thread that no interrupt reaches.
  def test_a_program_that_ends_during_a_refresh_still_keeps_the_new_tokens
    program = <<~'RUBY'
      require 'timeout'
      code = File.read('README.md')[/```ruby\n(lock = Mutex\.new.*?)```/m, 1].sub('TradersPost::Client.new(token_provider:', 'keep(token_provider:')
      def keep(token_provider:) = token_provider
      Tokens = Struct.new(:access_token, :refresh_token, :fresh) { def expired?(_margin) = !fresh }
      tokens = Tokens.new('old', 'refresh-1', false)
      oauth = Object.new
      def oauth.refresh(refresh_token:) = (sleep 0.3; Tokens.new('new', 'refresh-2', true))
      def save(tokens) = puts("saved #{tokens.refresh_token}")
      provider = eval(code + "\nclient")
      begin
        Timeout.timeout(0.05) { provider.call }
      rescue Timeout::Error
        exit 3
      end
    RUBY
    out = IO.popen(['ruby', '-e', program], chdir: File.join(__dir__, '..'), err: %i[child out], &:read)

    assert_equal "saved refresh-2\n", out
    assert_equal 3, $?.exitstatus
  end

  # `save` runs outside the lock: one that calls the API with the client does not stand in its own way.
  def test_the_readme_provider_can_be_used_by_save
    oauth = GatedOAuth.new
    used = []
    provider = nil
    saved = []
    saved.define_singleton_method(:<<) { |_token| used << provider.call }
    provider = readme_provider(oauth, saved)
    oauth.answers << renewed

    assert_equal 'new-access', provider.call
    assert_equal ['new-access'], used
  end

  def test_the_readme_provider_makes_one_refresh_for_two_callers
    oauth = GatedOAuth.new
    provider = readme_provider(oauth, [])
    first = Thread.new { provider.call }
    oauth.entered.pop
    second = Thread.new { provider.call }
    Thread.pass until second.status == 'sleep'
    oauth.answers << renewed

    assert_equal %w[new-access new-access], [first.value, second.value]
    assert_equal ['refresh-1'], oauth.sent
  end

  def test_the_readme_provider_never_sends_a_refresh_token_again_after_a_refresh_that_failed
    oauth = GatedOAuth.new
    provider = readme_provider(oauth, [])
    oauth.answers << TradersPost::ConnectionError.new('no answer')

    assert_raises(TradersPost::ConnectionError) { provider.call }
    error = assert_raises(RuntimeError) { provider.call }
    assert_includes error.message, 'Sign in again'
    assert_equal ['refresh-1'], oauth.sent
  end
end
