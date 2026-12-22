# frozen_string_literal: true

# The sign-in of an app, step by step, against a stand-in server: the credentials are made up and nothing leaves this program.
# In your app, leave out http_client:, keep the state and the code verifier in the person's session between steps 2 and 4, and send the
# person to request.url.
# Run: ruby examples/oauth.rb
require 'json'
require 'uri'
require 'traderspost'

REDIRECT_URI = 'https://app.example/callback'
ISSUER = 'https://api.traderspost.io'

# Answers the token endpoint like the real one: a code works for the first token, a refresh token renews it.
fake_server = lambda do |request|
  form = URI.decode_www_form(request.options[:body].to_s).to_h
  body = { access_token: "access-for-#{form['grant_type']}", token_type: 'Bearer', expires_in: 3600, refresh_token: 'fake-refresh-token',
           scope: TradersPost::Scope.defaults.join(' ') }
  Typhoeus::Response.new(code: 200, body: JSON.generate(body), return_code: :ok)
end

# 1. Make the helpers with your app. They need no token and no client.
oauth = TradersPost::OAuth.new(client_id: 'my-app', client_secret: 'fake-client-secret', http_client: fake_server)

# 2. Build the authorization request: keep state and code_verifier on your server (in the person's session), send the person to url.
request = oauth.new_authorization_request(redirect_uri: REDIRECT_URI, scopes: TradersPost::Scope.defaults)
puts "send the person to #{request.url}"

# 3. The person approves, and the server sends them back to REDIRECT_URI. Here is that address, made up.
callback_url = "#{REDIRECT_URI}?code=fake-code&state=#{URI.encode_www_form_component(request.state)}&iss=#{URI.encode_www_form_component(ISSUER)}"

begin
  # 4. Read the redirect: the code comes only when the state is yours and the answer is from the server you asked.
  code = TradersPost::OAuth.parse_callback(callback_url, state: request.state, issuer: ISSUER)

  # 5. Trade the code for tokens. A code works once.
  tokens = oauth.exchange(code: code, redirect_uri: REDIRECT_URI, code_verifier: request.code_verifier)

  # 6. Use the access token: it acts for the person who approved, within the scopes they approved.
  client = TradersPost::Client.new(tokens.access_token)
  puts "signed in with #{tokens.scopes.join(' ')}; the client is a #{client.class}"

  # 7. Renew when the access token is (nearly) expired, and store the new refresh token: it changes at each renewal. The margin is in
  # seconds; this one is larger than the 3600 s of the fake token, so the example takes the renewal path (use a minute or so in your app).
  if tokens.expired?(7200)
    tokens = oauth.refresh(refresh_token: tokens.refresh_token)
    puts "renewed, with #{tokens.scopes.join(' ')}"
  end
rescue TradersPost::OAuthError => e # the person said no (access_denied), a wrong state, a refused code
  puts "#{e.code}: #{e.description}"
  raise
rescue TradersPost::ConnectionError, TradersPost::TimeoutError => e # no answer
  puts e.message
  raise
end
