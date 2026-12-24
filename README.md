# TradersPost Ruby SDK

The Ruby client for the [TradersPost API](https://docs.traderspost.io). Use it to
read and change your account, strategies, subscriptions, orders and positions from Ruby code.

| Property | Value |
|---|---|
| Package | gem `traderspost` (`require 'traderspost'`) |
| Requires | Ruby 3.1 or newer |
| API | `https://api.traderspost.io`, version 1 (`/v1`) |
| Status | **Preview.** Version 0.5.0 is published to RubyGems. |

## Install

Add the gem to your `Gemfile` and run `bundle install`:

```ruby
gem 'traderspost'
```

Or install it directly: `gem install traderspost`. The library is loaded with `require "traderspost"`.

**Ruby on macOS:** the Ruby that ships with macOS is 2.6, too old for this gem. Install a current one (`brew install ruby`, or a version manager such as mise or rbenv) and check `ruby -v` is 3.1 or newer.

**Streaming needs one more gem.** `client.stream` uses `websocket-driver`, which the gem does not install (a program that only calls the REST API never loads it, and a gem cannot declare an optional dependency). With Bundler, add this line to your `Gemfile` next to `traderspost`:

```ruby
gem 'websocket-driver', '~> 0.7'
```

Without Bundler: `gem install websocket-driver`. If it is missing, `client.stream` raises `TradersPost::StreamDependencyError` with this line in its message. The gem declares everything else it needs (`typhoeus`, and `bigdecimal` and `logger`, which Ruby no longer loads under Bundler unless a gem declares them), so `websocket-driver` is the only line to add.

## Authentication

Every call sends `Authorization: Bearer <token>`. A token is one of:

- a **personal API token**, made in your account settings, for your own account;
- an **OAuth access token**, which a trader's approval gives your app, for the accounts that approved it.

A token acts for one account and carries the scopes it was given. Live trading needs `write:trading:live`; the default scopes
cover reading, configuration and paper trading. Keep tokens out of source control: read them from the environment. When you
pass no token, `TradersPost::Client.new` reads `TRADERSPOST_TOKEN`; with neither, building the client raises `TradersPost::ConfigurationError`,
and no call ever sends an empty bearer.

**The default API is production.** Unless you point it elsewhere with `base_url:`, the client talks to `https://api.traderspost.io`, and a token for a live account trades with real money: set it before you run an example against a
development or staging host, or the token goes to production. The only environment variable the client reads for its
settings is `TRADERSPOST_TOKEN`: no variable changes the address, so a stray one cannot send your token to another server.
A token without `write:trading:live` cannot place a live order whatever the address.

## Sign in with OAuth

An app that acts for other people asks each person to approve it instead of asking for their tokens: the OAuth 2.1 authorization code
flow with PKCE (`S256`), which the API supports with refresh tokens and apps that register themselves. The result is an OAuth access
token for [Authentication](#authentication): the account of the person who approved, and the scopes they approved.
`TradersPost::OAuth` has one call for each step and needs neither a token nor a client. It sends nothing for the steps that need no server.

1. **Make the helpers** with your app: `TradersPost::OAuth.new(client_id: ...)`. An app is a client id you registered (`oauth.register(name:, redirect_uris:)`), or the
   `https` address of a file it hosts (`TradersPost::OAuth::ClientMetadataDocument` writes it). A server other than production says where its sign-in
   page is: read it with `oauth.discover` and give it to the helpers with `oauth.with_metadata(metadata)`. Reading it checks that
   the server's `issuer` is exactly the address you asked, character for character. The helpers use `https` for every address; plain
   `http` is accepted only for `localhost`, `127.0.0.1` and `[::1]`.
2. **Build the authorization request** with `oauth.new_authorization_request(redirect_uri:, scopes:)`: the address to send the person to, the redirect address you
   registered, and the scopes you ask for (`TradersPost::Scope` and `TradersPost::Scope.defaults`; leave them out and the request names none, which the API reads as the
   two read scopes only; the helpers' default set, which you pass yourself, is read, configuration, paper trading and the two streams,
   never live trading). It returns `url`, `state` and `code_verifier`. Keep the state and the
   code verifier on your server, in the person's session, **never in the address or the browser**.
3. **Send the person to the address.** They sign in to TradersPost and approve or refuse.
4. **Read the redirect** with `TradersPost::OAuth.parse_callback(callback_url, state:, issuer:)`: it gives the code only when the state is the one you kept and the answer
   comes from the authorization server you asked (the `iss` of RFC 9207). A redirect that repeats `state`, `iss` or `code` is refused.
   When the person said no, or anything is wrong, it raises `TradersPost::OAuthError`, and the code is not used.
5. **Trade the code for tokens** with `oauth.exchange(code:, redirect_uri:, code_verifier:)` and the code verifier. A code works once: using it twice is an
   `invalid_grant` that also revokes the tokens it gave. If the call ends without an answer (a connection or timeout error, or a call
   you cancelled or aborted), or with an answer that cannot be used (a proxy's 5xx, not JSON, too large), the server may already have
   spent the code: start the sign-in again rather than send it twice.
6. **Use the access token** as the token of the client, where you would pass a personal API token ([Authentication](#authentication)).
7. **Renew it** with `oauth.refresh(refresh_token:)` before it ends (`tokens.expired?(margin)`, the margin in seconds says when). The refresh token changes at each renewal:
   **store the new one**, and keep the tokens like passwords. A renewal may ask for fewer scopes than the approval gave, never more.
   A renewal that ends without an answer (a connection or timeout error, or a call you cancelled or aborted), or with an answer that
   cannot be used (a proxy's 5xx, not JSON, too large), may already have spent the old refresh token, and sending a spent one again
   revokes the whole grant: sign the person in again instead of retrying with it.
   A program that renews by itself (a token provider) therefore forgets the refresh token before it sends it, and keeps the new tokens in
   memory before it stores them, so a failure of either step never sends a spent token. It lets a renewal that has started finish and
   keeps its tokens, also when the caller that needed them gives up or the program is about to end.
   Programs that share one stored token need a lock that all of them take. Under it, each reads the stored tokens again and renews only
   if those have expired. It stores them **without** the refresh token before it sends it, so none is there to be sent twice, and stores
   the new tokens before it lets the lock go. If the renewal fails, it puts the old token back and never sends it again itself: another
   program, or a restart, may try it once. A program that finds no refresh token signs the person in again.

The tokens come back as `TradersPost::OAuth::TokenSet`. The SDK does not store them, does not renew them by itself and does not listen for the
redirect: your app does, in the way its kind of app does it (a web page, a command line tool on a loopback address, a private-use
address scheme on a phone). Printing a `TradersPost::OAuth::TokenSet` or turning it into JSON leaves the
tokens out on purpose, so store the access token, the refresh token, the expiry and the scopes yourself
(in an encrypted store, like a password) and rebuild the `TradersPost::OAuth::TokenSet` from them with `TradersPost::OAuth::TokenSet.new(access_token:, refresh_token:, scopes:, expires_at:)`.

**A server-side app with a secret** (a confidential app) passes it to the helpers (`client_secret:` (sent in the body; add `client_auth: :client_secret_basic` for HTTP Basic)), which send it in the body of the
token request, or as HTTP Basic when you choose that: never both. Keep the secret out of source control, as for a token. A public app (a program people
install, a single-page app) has no secret and relies on PKCE.

**Errors.** Every refusal of an OAuth endpoint is `TradersPost::OAuthError`, and it is not an error of a call of the API. It carries
`code`, `description`, `status`, `retry_after` and `challenge`: `invalid_grant` (a code or refresh token that is used, expired or revoked: sign the person in again),
`invalid_client` (a wrong secret), `invalid_scope`, `invalid_target`, and `temporarily_unavailable` with the wait it asks for when the
token endpoint's limit of 30 requests a minute for each app and address is passed. A server that cannot be reached is the connection or
timeout error of the SDK, as for any call. The helpers never follow a redirect, because a token request carries a secret: an answer that is
a redirect is a `bad_response`. If you give the helpers your own HTTP client, it must not follow redirects either.

```ruby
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
```

[`examples/oauth.rb`](examples/oauth.rb) is compiled by CI.

**A token that changes while the program runs.** `token_provider:` takes the place of the token: the client calls it before every request and
before every streaming session, keeps no value and refreshes nothing. Keep the `TokenSet`, refresh it when it is `expired?` and return
`access_token`. A refresh token works once, and sending a spent one revokes the grant: the mutex starts one refresh at a time (streams call
the provider from their own threads), the refresh token is forgotten before it is sent (a refresh that fails may have spent it, so the
person signs in again), and the new tokens are kept in memory before they are stored (a store that fails leaves the program with the good
ones). The refresh runs in a thread of its own, so a caller that times out or is killed (`Timeout.timeout`, `stream.stop`) does not lose
tokens the server has already rotated, and Ruby lets it finish before the program ends.

The mutex covers one process, and so does the code below. Programs that share one stored token also need a lock that all of them take (a
lock on a file or a database row), held until the new tokens are stored: `save` then goes inside that lock, though still outside the
mutex. Under it, each one reads the stored tokens again, refreshes only if those have expired too, with the refresh token it just read,
and takes that token out of the store before it sends it (step 7 above). Forked workers (Puma, Unicorn) are such programs: each keeps its
own copy of the tokens, so without the lock and the second read two workers send the same refresh token, and the person has to sign in
again. Open the lock and build the client after the fork: workers that inherit an open lock file share its lock.

```ruby
lock = Mutex.new
unsent = tokens.refresh_token # the refresh token that was never sent
renewal = nil # the thread of the latest refresh

client = TradersPost::Client.new(token_provider: lambda do
  # Nothing interrupts this block, so a refresh token is never forgotten without its refresh being started.
  waiting = Thread.handle_interrupt(Object => :never) do
    lock.synchronize do
      next nil unless tokens.expired?(60)
      next renewal if renewal&.alive?

      spent = unsent or raise 'Sign in again: there is no refresh token that is safe to send.'
      unsent = nil # never sent twice
      renewal = Thread.new do
        Thread.current.report_on_exception = false # the callers that wait for it get the error
        Thread.handle_interrupt(Object => :never) do
          fresh = oauth.refresh(refresh_token: spent)
          lock.synchronize do
            tokens = fresh # in memory first
            unsent = fresh.refresh_token
          end
          begin
            save(fresh) # your storage, outside the lock: a slow one holds up no other call
          rescue StandardError => e
            warn "The new tokens are not stored: #{e.message}"
          end
        end
      end
    end
  end
  waiting&.value # a caller may give up here: the refresh goes on
  lock.synchronize { tokens.access_token }
end)
```

A provider that raises or returns an empty token fails the call with `TradersPost::TokenProviderError` (a `ConfigurationError`, with what
your code raised as its `cause`) before anything is sent, so a write is never of unknown outcome because of it. A stream that has
never connected ends with that error; once it has connected, a reconnect or a renewal asks the provider again after its back-off.

**A private certificate authority.** `TradersPost::OAuth.new(ca_file: 'ca.pem')` takes the same option as the client.

## Quick start

```ruby
require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN'))

strategies = client.strategies.list(owned: true)

strategies.data.each do |strategy|
  puts "#{strategy.id} #{strategy.name}"
end
```

[`examples/quickstart.rb`](examples/quickstart.rb) is this snippet, and CI compiles it.
[`examples/dry_run_order.rb`](examples/dry_run_order.rb) lists strategies, then previews an order and handles the errors.

## The client

`TradersPost::Client.new(token)` is the entry point. It has one reader per group of the API (`account`, `brokers`, `connection_accounts`, `connections`, `options`, `orders`, `positions`, `quotes`, `signals`, `strategies`, `streaming`, `subscriptions`, `tickers` and `trades`) with one method per operation, named for what it does: the name the `tp` command line gives the operation.

Options are keyword arguments (a keyword a method does not have is an error, see [Errors](#errors)):

```ruby
account = client.account.get
strategies = client.strategies.list(owned: true, limit: 50)
order = client.orders.create(
  'connection-account-id',
  TradersPost::CreateOrderInput.new(symbol: 'AAPL', side: 'buy', order_type: 'market', quantity: '10', time_in_force: 'day')
)
```

Requests and responses are the models of the gem (`TradersPost::StrategyList`, ...). Ids are strings (a broker's order id is not always a UUID): pass a model's `id` back
as it is. A member that is not set is left out of the request.

`modify` takes its input as `create` does: `client.orders.modify(account_id, order_id, TradersPost::ModifyOrderInput.new(limit_price: '210.05'))`
(`body:` works too).

**Enums are plain strings** (`side: 'buy'`, `order_type: 'market'`); constants such as `TradersPost::OrderSide::BUY` hold the same strings. The documentation of each parameter lists
the allowed values (`order_by`: `name`, `newest_first`, `last_updated`).

**Lists** that the API takes as a comma separated string (`symbols`, `asset_classes`, `fields`) take an Array as well:
`client.quotes.list(account_id, %w[AAPL MSFT])`.

**Models** print what is set (`#<TradersPost::Strategy id="..." name="Momentum">`), with a webhook address or a stream ticket hidden, and have `to_h`, whose times are `Time` objects, and
`to_json`, which writes them as RFC 3339 with their fraction of a second. A signal's `payload`
is the hash the API echoes (the webhook's camelCase keys); `signal.payload_attributes` has it with snake_case symbol keys, the style of
`SignalPayload`.

## Configuration

```ruby
client = TradersPost::Client.new(
  ENV.fetch('TRADERSPOST_TOKEN'),
  base_url: 'https://api.traderspost.io', # default
  timeout: 30,                            # seconds a call may take in total, default 30
  user_agent: 'my-app/1.0',               # appended to the User-Agent
  ca_file: '/etc/ssl/my-ca.pem',          # a private certificate authority
  proxy: 'http://proxy.internal:3128',    # an HTTP proxy
  gateway_url: 'wss://relay.internal:8443' # streams only: another gateway than the one a session names
)
```

| Option | Default | |
|---|---|---|
| `base_url:` | `https://api.traderspost.io` | Another host, for a test server, with no user, password, query or fragment. |
| `timeout:` | `30` | Seconds. A call that takes longer raises `TradersPost::TimeoutError`. |
| `user_agent:` | none | Added after `traderspost-ruby/<version>`. |
| `token_provider:` | none | In place of the token: a callable that returns the current access token, called before every request and streaming session. `timeout:` does not cover it: a provider that blocks, blocks the call, so give it a timeout of its own. See "Sign in with OAuth". |
| `ca_file:`, `proxy:` | system trust store, none | A PEM bundle of authorities to trust (a private certificate authority), for REST calls and streams (`TradersPost::OAuth` takes it too; an empty value counts as unset, a file that cannot be read raises `TradersPost::ConfigurationError`), and a proxy. `proxy:` takes what libcurl does, `[scheme://][user:password@]host[:port]` with the scheme `http`, `https`, `socks4`, `socks4a`, `socks5` or `socks5h`; a stream opens its own tunnel, so it takes an `http://` address only and `client.stream` raises `TradersPost::ConfigurationError` for another. Left out, REST calls follow the proxy variables of the environment (`https_proxy`...) and streams connect directly; `proxy: ''` uses no proxy at all. There is no switch to skip the TLS checks: a failed check raises a `TradersPost::ConnectionError` that says so. |
| `gateway_url:` | the address each streaming session gives | Streams only: connect `client.stream` to another WebSocket gateway (`wss://relay.internal:8443`), for a staging or local gateway or a relay. Its scheme, host and port replace those of the session's address, and its path, if it has one (`wss://proxy.example/tp`), is kept in front of the session's path; `http` and `https` mean `ws` and `wss`. A value with a query, a fragment, credentials, no host or another scheme raises `TradersPost::ConfigurationError` at once (when the client is built, or `client.stream` with the option). It can be passed per stream: `client.stream(market: %w[AAPL], gateway_url: '...')`. The REST calls still go to `base_url`. |
| `http_client:` | Typhoeus | Anything that responds to `call(request)`: it takes a `Typhoeus::Request` and answers a `Typhoeus::Response`. See "Testing your code". |

The same in every SDK:

- **Token.** Pass it as the first argument, or set `TRADERSPOST_TOKEN`; [Authentication](#authentication) says what happens with neither.
- **Production by default.** The client calls `https://api.traderspost.io` unless you set `base_url:`; [Another environment](#another-environment-development-and-testing) shows the options and the opt-in helper that read an address.
- **Gateway.** `gateway_url:` moves the streams only (a path on it, such as a proxy at `/tp`, is kept in front of the stream path); left out, a stream connects to the address its streaming session names. The ticket is sent to that host: name only one you trust.
- **Timeout.** 30 seconds by default, for the headers and the body of one request.
- **Sharing.** A client keeps no state a call changes, so one instance can be shared by every thread. It holds no connection that needs closing. The generated HTTP classes are private: there is no global configuration to change.

## Another environment (development and testing)

A client talks to production unless you say otherwise ([Authentication](#authentication)). Pointing it elsewhere is always explicit, in one of
three ways, and the SDK never reads an address from the environment on its own.

1. **Options**: `base_url:` for the API and `gateway_url:` for the stream gateway (see [Configuration](#configuration)).
2. **The opt-in helper** `TradersPost::Client.from_env` reads `TRADERSPOST_TOKEN`, `TRADERSPOST_BASE_URL` and `TRADERSPOST_GATEWAY_URL`, and nothing else, when you call it. An argument you pass wins over its variable. An empty variable counts as unset. The URLs come from `TRADERSPOST_BASE_URL` and `TRADERSPOST_GATEWAY_URL`; the other options (`ca_file:`...) are passed as keywords. It is for development, tests and the CI of your own app; a customer-facing app uses `TradersPost::Client.new(token)`.
3. **A private certificate authority** (a development stack with its own CA): `ca_file:` takes a PEM bundle to trust, for the REST calls and for the stream socket both. It is tested against a local TLS server signed by a throwaway CA.

Trust the CA rather than turning certificate verification off: the token travels in every request.

```ruby
# frozen_string_literal: true

# Points the client at a development or staging stack that has its own certificate authority. Nothing here calls the API.
require 'traderspost'

# 1. Options: the address is only ever what you pass.
dev = TradersPost::Client.new(
  ENV.fetch('DEV_TOKEN'),
  base_url: 'https://api.dev.example',
  gateway_url: 'wss://stream.dev.example',
  ca_file: 'dev-ca.pem' # a PEM bundle of the authorities to trust; there is no way to skip the certificate checks
)

# 2. For development, tests and the CI of your own app: TRADERSPOST_TOKEN, TRADERSPOST_BASE_URL and TRADERSPOST_GATEWAY_URL,
#    read only when you call from_env (an argument still wins; an empty variable counts as unset).
from_the_environment = TradersPost::Client.from_env(ca_file: 'dev-ca.pem')

puts dev.inspect, from_the_environment.inspect
```

[`examples/another_environment.rb`](examples/another_environment.rb) is this snippet, and CI compiles it.

## Pagination

A list call answers one page: `data` holds the items and `pagination.next_cursor` the cursor of the next page. To walk every item without handling cursors, use the `list_all` twin of a list method (`client.strategies.list_all`, `client.subscriptions.list_all`, ...), which takes the same keywords and returns an `Enumerator` over the items of every page. It requests a page only when the loop needs one, so you can stop early and the requests stop with you: nothing is read ahead, and no helper collects everything (each page is one request, so you decide how many to make). It keeps the filters you set, `limit` sets the size of a page, and the walk ends when the API says there is no next page or a page repeats its cursor. An error from the API raises from the loop. Quotes and the expirations and strikes of options are not paged, so there is no next page to ask for: a call quotes at most 25 symbols, and strikes are the 12 rows nearest the current price unless you ask for more (200 at most).

```ruby
client.strategies.list_all(owned: true, limit: 100).each do |strategy|
  puts strategy.name
end
```

`first(10)` and `lazy` stop early.

## Per-call options

The options of a call apply to that call only; the client is untouched.

Every method takes a last keyword, `request_options:` (a `TradersPost::RequestOptions` or a Hash), for this call only:

| Option | Meaning |
|---|---|
| `timeout:` | This call's deadline, for the headers **and** the body, instead of the client's. In seconds. A call stalled on its body raises `TradersPost::TimeoutError`. |
| `idempotency_key:` | A write only: the key this call is sent with, instead of the random one. A read or a preview given one is an invalid-argument error, since a key means nothing there. The same as the `idempotency_key:` keyword of a write (a preview has none). |
| `headers:` | Extra request headers for this call (a trace id). `Authorization`, `Content-Type`, `Accept`, `User-Agent` and `Idempotency-Key` are the SDK's (add to the User-Agent with the client's own option): naming one is an invalid-argument error, and nothing is sent. `User-Agent` is refused too (add to it with the client's `user_agent:` option), and so is `Host`. |
| `on_response:` | A callback that receives the status, the headers and the request id of the final answer, an error answer included. It receives the status, headers, request id and retry-after, and is not called for a failure without an answer. |
| Cancelling: none | Ruby has no cancellation handle for a call that blocks its thread: `timeout:` (on the client or in `request_options:`) is the only way to bound it. `Timeout.timeout` and `Thread#kill` do not cut a request of the default HTTP client short, since Ruby cannot interrupt libcurl while it waits: they take effect when the request ends. |

```ruby
client.orders.create(account_id, order, request_options: { timeout: 5, headers: { 'X-Trace-Id' => trace_id },
                                                           on_response: ->(info) { puts "#{info.status} #{info.request_id}" } })
```

`list_all` passes the options to every page request. There is no per-call retry option: the SDK never retries.

## Dry runs

An operation that changes something and can be previewed comes as two methods: `enable` does it and answers what
it came to, and `preview_enable` sends the same request as a dry run (`dry_run=true`), changes **nothing** and answers
what the call would do. The API wraps a dry run as `{dry_run, result, preview}`; the SDK takes the member out for you, so a preview
is a model of its own (such as `StrategyTogglePreview`), never an envelope you have to take apart. A preview needs the same scopes
as the write. It changes nothing, so it takes no idempotency key.

```ruby
preview = client.strategies.preview_enable('strategy-id')
preview.would_change.each { |strategy| puts "would enable #{strategy.name}" }

enabled = client.strategies.enable('strategy-id')
puts enabled.changed
```

[`examples/dry_run_order.rb`](examples/dry_run_order.rb) previews an order on a connection account and handles the errors; CI compiles it.

A preview is sent without an `Idempotency-Key`: it changes nothing, so it needs none.

## Errors

Every error the gem raises is a `TradersPost::Error`; `rescue TradersPost::Error` catches them all.

API errors share the branch `TradersPost::ApiError`, with a subclass for each status in the table below; any other status is `TradersPost::ApiError` itself, so no refusal is lost. Connection, timeout, configuration and invalid-argument errors are outside that branch: no whole answer arrived, or nothing was sent.

| Status | Class | When |
|---|---|---|
| 400 | `BadRequestError` | the request is malformed (a cursor that is not one, a body that is not JSON) |
| 401 | `AuthenticationError` | the token is missing, wrong, expired or revoked |
| 402 | `PaymentRequiredError` | the plan does not include it |
| 403 | `PermissionError` | the token lacks a scope (`required_scopes` names them), or the account may not do this |
| 404 | `NotFoundError` | there is no such thing on this account |
| 409 | `ConflictError` | the call conflicts with the state, or its `Idempotency-Key` is in use by a call still running (`idempotency_in_progress`) |
| 422 | `ValidationError` | a value is refused: `errors` lists each field and why; the list is empty when the whole request is refused (`order_refused`, `idempotency_key_reused`), so switch on the code |
| 429 | `RateLimitError` | too many requests; `retry_after` says how long the API asks to wait |
| 5xx | `ServerError` | the API or a broker behind it failed |
| any other (405, 410, 413, ...) | `ApiError` itself | a refusal without a kind of its own |
| 2xx | `DecodeError` | the answer cannot be read as what the operation documents |
| none | `ConnectionError` | no whole answer arrived: refused, reset, cut off, DNS, TLS |
| none | `TimeoutError` | the deadline passed, before the headers or while the body was read |
| none | `ConfigurationError` | the client was built without a token, or with an option that cannot work: nothing was sent |
| none | `InvalidArgumentError` | an argument the client refuses before sending it: nothing was sent |

```ruby
begin
  client.strategies.get('strategy-id')
rescue TradersPost::NotFoundError
  puts 'no such strategy'
rescue TradersPost::ValidationError => e
  e.errors.each { |violation| puts "#{violation.field}: #{violation.message}" }
rescue TradersPost::RateLimitError => e
  puts "slow down: the API asks to wait #{e.retry_after} s"
rescue TradersPost::Error => e
  puts "#{e.status} #{e.code}: #{e.message} (request #{e.request_id})"
end
```

What an error holds (the status, the headers, the body and the problem only when the API answered):

| Member | Holds |
|---|---|
| `status` | the HTTP status (`nil` when there was no answer) |
| `code` | the API's stable problem code (`not_found`, `validation_failed`, `rate_limited`, ...): switch on it, not on the message |
| `message` | what happened in a sentence: the problem's `detail`, else its `title`. It never holds the headers or the body, so it is safe to log. |
| `problem` | the parsed `application/problem+json` body |
| `request_id` | the id to quote to TradersPost support (the problem's, else the `X-Request-Id` header) |
| `retry_after` | how long the API asked to wait, from `Retry-After` as seconds or as an HTTP date (a `Float`; `nil` when absent) |
| `headers` | all the headers of the answer |
| `body` | the body of the answer, not parsed |
| `idempotency_key` | for a write, the `Idempotency-Key` it was sent with (yours, or the one the SDK made), also when no whole answer came; empty for a read |
| `retryable?` | advice: whether sending the same call again is safe (below) |
| `outcome_unknown?` | whether a write may have been applied (below) |

Every error answers all of these; the ones that need an answer are `nil` (or empty) when there was none. A `ConnectionError` or a `TimeoutError` of the network keeps libcurl's reason in `cause` and in `return_code` (`:couldnt_connect`, `:operation_timedout`, ...). An error raised into a write (by an `http_client:`, `Thread#raise`) is named in the message and is not kept as the cause. `ValidationError#errors` lists a `field` and a `message` for each violation. `DecodeError` is a 2xx the gem cannot read. A `2xx` answer of `strategies.get_webhook`, `strategies.rotate_webhook` or `streaming.open`, and of the OAuth `exchange`, `refresh` and `register`, holds a secret, so no error keeps it: `body` is empty and the message says it was left out. Every other error keeps the body, and no message quotes a body that could not be read. `SecretNotReplayedError` (`code` `secret_not_replayed`) is a `strategies.rotate_webhook` answered without the new URL, as a repeat with the same key is: read the URL with `strategies.get_webhook` and do not rotate again. An `http_client:` that raises on a write, whatever it raises, leaves `outcome_unknown?` true, and so does one that answers a write without a status: it may have tried more than once, so it is never taken as not sent. `CallbackError` is an `on_response:` callback that raised after a write: the API had answered, `status` says how (on an error status `code`, `problem` and `request_id` are the API's), and `outcome_unknown?` and `idempotency_key` say what to repeat. Its `cause` is what the callback raised, except for `strategies.rotate_webhook` and `streaming.open`: there the message names its class and there is no cause, since it can repeat a secret. What a callback raises after a read or a preview passes through unchanged. `ConfigurationError` covers a bad option, base URL or gateway URL, or no token (and both a token and a `token_provider:`); `TokenProviderError` (a `ConfigurationError`) is a provider that raised or gave no token; `StreamDependencyError` (a `ConfigurationError`) is `client.stream` without the `websocket-driver` gem; `StreamClosedError` (`close_code`, `endpoint`) is a stream that ended for good, with close 4400 or 4403, or its subclass `StreamReplacedError` for 4409, or its subclass `StreamSubscriptionRefusedError` for a refused subscription.

The models do not validate: the API does, and answers 422. A keyword a method does not have is an `InvalidArgumentError` that lists the valid ones: `client.tickers.list(q: 'AA')` says `unknown keyword :q for tickers.list; valid keywords: query:, exchange:, ... (did you mean query:?)`. An uncaught error prints its message, then its status, code and request id (`(HTTP 404, not_found, request id 4f3c...)`, Ruby 3.2 and newer), so the id to quote to support is in the log.

`retryable` is advice only: the SDK never retries a call, you decide. **`outcome_unknown`** is true only for a write that may have been applied and for which there is no definitive answer: a problem body that says `outcome_unknown: true` marks a write so on any status, a `4xx` included, as is a write answered `409` `idempotency_in_progress` (or a `409` whose body names no code), and a read and a preview never are; [Retries and idempotency](#retries-and-idempotency) says when, and what to do then.

## Retries and idempotency

**The SDK never retries a call: handle a failure yourself.** One call is one request: no repeat, no backoff, no sleeping on `Retry-After`, and no
option to turn retries on. Whether to repeat a call, when and how many times is yours to decide. A timeout, a `429`, a `5xx` or a lost connection
fails the call at once with an error (`Error`), and it holds what you need to decide (see [Errors](#errors)). **Around a write, do not rely on `Timeout.timeout`.** The `Timeout::Error` it raises answers neither `idempotency_key` nor `outcome_unknown?`: treat it as an unknown outcome, and repeat only with the key you passed yourself as `idempotency_key:`. A call bounded by `timeout:` raises `TradersPost::TimeoutError`, which answers both. The timeout covers
the whole answer, headers and body.

Every write (`POST`, `PUT`, `PATCH`, `DELETE`) carries an `Idempotency-Key`: a random UUID for each call, or yours (`idempotency_key:`). The error of a
failed write names the key it was sent with (`error.idempotency_key`). To repeat a write, send it again with the **same** key: the API answers the first
result if the call was applied and applies it once if not, so nothing is done twice. A new key is a new call. The API keeps a key for 24 hours and answers a
repeated key with the first result and the header `Idempotent-Replayed: true`. One answer is not repeated in full: the new URL of a rotated
strategy webhook is a secret, so a repeated key of that call says the rotation was applied and leaves the URL out, and the SDK reports it as an
error with the code `secret_not_replayed`. Read the URL with `client.strategies.get_webhook(id)`; do not
rotate again with a new key, which replaces the URL again. A call that failed before anything was applied does not use its key up. When
the answer says the key is kept (`Idempotency-Key-Kept: true`) the call may have been applied: the same key is refused with a `409`
`idempotency_in_progress` until the first call is settled, so read the state first. A missed order is better than a duplicate one.

```ruby
begin
  client.orders.create(account_id, order)
rescue TradersPost::RateLimitError => e
  sleep(e.retry_after || 1)            # nothing was applied: wait what the API asked, then send it again
  client.orders.create(account_id, order, idempotency_key: e.idempotency_key)
rescue TradersPost::Error => e
  raise unless e.outcome_unknown?

  # The outcome is unknown. The same key returns the first answer if the order was placed, and places it once if not.
  client.orders.create(account_id, order, idempotency_key: e.idempotency_key)
end
```

`retryable?` is **advice only**, and the SDK never acts on it. It is true only where repeating the same call (a write: with the same idempotency key)
is safe:

- A read: after a `429`, `502`, `503` or `504`, and when no whole answer came (a timeout included).
- A write: only after a `429`, after a `503` that carries `Retry-After` and does not say `outcome_unknown` or `Idempotency-Key-Kept: true`, and after a
  connection that failed before the request was sent (host not found, connection refused).
- A write that reaches a broker (placing, modifying or cancelling an order, cancelling all orders, closing a position, closing all positions, and the
  previews of them): only after a `429` (the API's own rate limit, nothing reached the broker) or a connection that failed before the request was sent,
  never after a `503`.
- It is false for a write after a bare `502`, `503` or `504`, a timeout, a lost connection or a body that stalled (it may have been applied: read the
  state, then decide), and for every other `4xx`.

`outcome_unknown?` is true only for a **write** that may have been applied, with no definitive answer. A problem body that says
`outcome_unknown: true`, or an answer with `Idempotency-Key-Kept: true`, marks a write unknown on **any** status, a `422` or a `500` included. It is also true for a write after a timeout, a lost connection or a
stalled body once the request was sent, a success answer that cannot be read, a `408`, or a bare `502`, `503` or `504` (a `503` without `Retry-After`); a `500` or any other `5xx` never counts on its own for a write that does not reach a broker. For a write
that reaches a broker (the list above) any `5xx` (`500`, `502`, `503` with or without `Retry-After`, `504`) and a `408` leave the outcome unknown,
whatever `Retry-After` or the body say: the API cannot tell whether the order reached the broker. A `5xx` whose
compressed body cannot be read leaves any write of unknown outcome, also with `Retry-After`: the unread body may have said so. It is never true for a read or a preview (a dry run
changes nothing), whatever the answer says, nor for a failure before the request was sent, nor for a `429` or another `4xx` whose body and headers do not say it
(one exception, below), and never together with the advice to retry. **When the
outcome is unknown the call may have been applied: read the state, or repeat it with the same idempotency key; never repeat it with a new key.**

The exception is a write answered `409` `idempotency_in_progress`, or a `409` whose body names no code: its outcome is unknown too, because the answer does not say whether the first
call was applied. That code comes when a key is used again while the first call is still running (also when the HTTP library underneath sent the same request
a second time over a connection that had died), or when the key was kept by a call that may have been applied. With `Retry-After` the first call is
still running: wait that long and send the same request with the same key. Without `Retry-After` the same key is not run again: read the state, and
only if the change did not happen send it with a new key.

Without a key of yours, calling `orders.create` again after a timeout or a lost connection makes a new key, so it may place a second order: repeat a write with
the key of the error. The same holds for `orders.modify`, `positions.close` and `close_all`. A preview (`preview_*`, `dry_run=true`) changes nothing and is
sent without a key. `client.with_response` shows the `Idempotent-Replayed: true` of a repeated key (`idempotent_replayed?`).

## The HTTP answer

A call answers the model, not the HTTP response. To read how the API answered (the status, the headers such as the rate limit, the request id to quote when you ask for help, and whether a repeated write was answered from its saved result by its `Idempotency-Key`), use `client.with_response`, which answers the same calls as a `TradersPost::Response`:

```ruby
response = client.with_response.orders.create('connection-account-id', order)
puts response.data.id
puts 'replayed' if response.idempotent_replayed?
```

`data` is the result, with `status`, `headers`, `request_id`, `retry_after` and `idempotent_replayed?`.

A call that fails gives you an error that carries the status, the headers and the request id (see Errors).

## Decimals

Money, quantities and prices are decimal strings on the wire and stay strings in every answer, so no digit is rounded or lost (`"190.45"`). The API takes a plain decimal in a request: digits, an optional minus sign and a fraction, no exponent. A request takes a `String` (`'0.1'`), a `BigDecimal` or an `Integer` for a decimal input, and sends the exact plain decimal string (`BigDecimal('0.3')` is `"0.3"`, never `3.0e-1`; `-0` is `"0"`). A `Float` and a `NaN` or infinite `BigDecimal` raise `TradersPost::InvalidArgumentError`, because a Float has already lost digits.

Do not build an amount from a binary float: `0.1 + 0.2` is not `0.3`.

## Streaming

Streaming gives you real-time **quotes, orders and positions** over WebSockets, as typed messages. It speaks the protocol of the
[streaming guide](https://docs.traderspost.io/docs/developer-resources/public-api-streaming), and a stream only reads: it never places,
changes or cancels an order. Decimals are strings, as everywhere in the SDK.

The API has two endpoints, one for market data and one for trading, and the token needs the scope of each one you use:

| Endpoint | Carries | Scope |
|---|---|---|
| market | `quotes` | `stream:market` |
| trading | `orders` and `positions` | `stream:trading` |

A **session** (`POST /v1/streaming/sessions`) lists the endpoints your token may use with one single-use **ticket** for each, the
`accounts` it can carry (with the `channels` each may receive) and the `limits` of your plan. The SDK opens a session for every connection,
connects each socket with its ticket, subscribes, and opens only the sockets your subscriptions need: quotes use the market endpoint,
orders and positions the trading endpoint. A plan allows a few connections for each endpoint (the `limits` of the session say how many), and
a newer connection beyond that closes the oldest with `4409`.

`client.stream` follows quotes, orders and positions in real time. It needs one extra gem, `websocket-driver`, which the REST client does not use: add `gem 'websocket-driver', '~> 0.7'` to your `Gemfile` (see [Install](#install)). Without it, `client.stream` raises `TradersPost::StreamDependencyError`, whose message names that line.

Quotes:

```ruby
# frozen_string_literal: true

# Streams quotes until you press Ctrl-C. Needs: gem install websocket-driver
# Run: TRADERSPOST_TOKEN=tp_pat_... ruby examples/stream_quotes.rb
require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN'))
stream = client.stream(market: %w[AAPL BTC-USD])

trap('INT') { Thread.new { stream.stop } }

begin
  stream.each do |event|
    case event
    when TradersPost::Stream::Quote
      puts "#{event.symbol} bid #{event.bid} ask #{event.ask}"
    when TradersPost::Stream::Notice
      puts "#{event.endpoint}: #{event.message}" if event.kind == :reconnecting
    end
  end
rescue TradersPost::StreamClosedError => e
  abort "the stream was refused (#{e.close_code}): #{e.message}"
end
```

Orders and positions:

```ruby
# frozen_string_literal: true

# Streams your orders and positions until you press Ctrl-C. Needs: gem install websocket-driver
# Run: TRADERSPOST_TOKEN=tp_pat_... ruby examples/stream_orders.rb
require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN'))
stream = client.stream(trading: true)

trap('INT') { Thread.new { stream.stop } }

begin
  stream.each do |event|
    case event
    when TradersPost::Stream::Snapshot
      puts "snapshot of #{event.stream} with #{event.items.size} items"
    when TradersPost::Stream::OrderUpdate
      puts "order #{event.order&.id} #{event.event} #{event.order&.symbol} #{event.order&.filled_quantity}"
    when TradersPost::Stream::PositionUpdate
      puts "position #{event.symbol} #{event.quantity}"
    when TradersPost::Stream::Notice
      warn "#{event.endpoint}: #{event.message}"
    end
  end
rescue TradersPost::StreamClosedError => e
  abort "the stream was refused (#{e.close_code}): #{e.message}"
end
```

`market:` takes symbols (or `{ symbols:, sources:, accounts:, min_interval_ms: }`; `accounts:` is `'all'` or connection account ids; `symbols:` is always required, `sources:` or not) and opens the market endpoint; `trading: true` (or `{ channels:, accounts:, asset_classes:, events: }`) opens the trading endpoint for orders and positions. Ask for one or both.

`each` yields one struct per message: `Hello`, `Subscribed`, `Quote`, `OrderUpdate`, `PositionUpdate`, `Snapshot`, `AccountStatus`, `SourceStatus`, `AccessChanged`, `ErrorMessage`, `Goodbye` and the rest, all in `TradersPost::Stream`. Decimals are strings, as in REST. Each has `endpoint` (`:market` or `:trading`) and `raw`, the message as a Hash, so a field the gem does not know yet is still there. A message type the gem does not know arrives as `Unknown`, never as an error. `Notice` and `Closed` tell you what the client did. Without a block, `each` returns an `Enumerator`. The stream runs on one thread for each endpoint.

**A streamed order is the REST `Order`.** An `order` message carries the complete order in the shape `GET /v1/connection-accounts/{id}/orders/{order_id}`
answers, so `OrderUpdate#order` is a `TradersPost::Order`, the very model `client.orders.get` returns: the same members (`quantity`, `filled_quantity`,
`limit_price`, `average_fill_price`, `status`, `legs` ...), with decimals as strings, and a `nil` member the broker did not report. Keep one code path for both.
`OrderUpdate#event` is what happened (`created`, `updated`, `partially_filled`, `filled`, `canceled`, `rejected`, `expired`, `replaced`), `#fill` the execution of a fill (`execution_id`, `quantity`, `price`),
and `#seq` rises by one per account and stream, so a gap in it means a missed message. `Snapshot#items` are `TradersPost::Order`s for the `orders` stream
and Hashes for `positions`. [Streaming](https://docs.traderspost.io/docs/developer-resources/public-api-streaming#example-frames) shows each frame with its Ruby object.

### Subscriptions

A subscription names what to watch:

- `quotes` take `symbols`, and optionally `min_interval_ms`: at most one quote of a symbol in that many milliseconds (the latest one).
- `orders` and `positions` take the `accounts` to follow, and can be narrowed by asset class and, for orders, by event.
- `accounts` is `"all"` (the default, accounts added later included) or a list of connection account ids.
- `sources` are TradersPost's own market data feeds (`massive`, `traderspost`: the `hello` lists them) for `quotes`. They are not accounts,
  they need no account at all, and naming only `sources` leaves `accounts` out.

Every subscription is sent again after each reconnect, so you subscribe once. A subscription over the limits of your plan is refused.

The gateway limits how fast commands may arrive, so the SDK paces what it sends: more than 15 subscriptions take a moment to start (100
take about 11 seconds), and so they do again after a reconnect. Those already accepted deliver meanwhile.

Change what you follow while it runs: `stream.subscribe(:market, %w[TSLA])` (or `stream.subscribe(:trading, channels: %w[orders])`) sends the subscription on the live socket within a fraction of a second, repeats it after every reconnect, and answers an id (`"m2"`). `stream.unsubscribe(id)` ends it; the subscriptions you started with are `"m1"` (market) and `"t1"` (trading). Both are safe from any thread, and `subscribe` connects an endpoint the stream is not on yet. When the session has no address for that endpoint (a token without `stream:trading`, or only TradersPost Paper accounts), the subscription ends with a `Notice` of kind `:no_endpoint` and the rest of the stream goes on; with nothing else subscribed, `each` raises `TradersPost::ConfigurationError`.

### TradersPost Paper accounts

A TradersPost Paper account is an account like any other, and it **streams quotes only**: its `channels` are `["quotes"]`, there is no
orders or positions stream for it, and naming it for them is refused by the gateway with `insufficient_scope`. A token whose only streamable
account is a Paper account (with `stream:market`) therefore gets a **market-only session**: the market endpoint, no trading endpoint. Its
quotes arrive tagged with the Paper account's id, for `accounts` `"all"` or for its id. `sources` stay available to name TradersPost's own
feeds. For orders and positions, stream a broker account that carries them (a broker's own paper account works), or poll the REST API
for the Paper account.

A subscription to orders or positions on a session with no trading endpoint (the token lacks `stream:trading`, or none of its accounts
carries orders and positions) is never retried: the stream ends at once, without connecting, with an error that says the session has no
trading endpoint. A token with only `stream:trading` and no account that streams orders or positions has no session at all: the API
answers `422` `no_streamable_accounts`.

`client.stream(market: { symbols: %w[AAPL], accounts: 'all' })` delivers quotes tagged with the Paper account's id (name its `connection_account_id` instead of `'all'` to follow just that account). `sources` name TradersPost's own feeds (`massive`, `traderspost`) and need no account at all, for example `client.stream(market: { symbols: %w[AAPL], sources: %w[massive] })`.

Asking for `trading:` on a session without a trading endpoint (no `stream:trading` scope, or no account that carries orders and positions) raises `TradersPost::ConfigurationError` from `each`, naming the cause, and ends the whole stream, a `market:` socket in it included. A token with `stream:trading` only and nothing that streams orders or positions gets `422 no_streamable_accounts`. Poll `orders.list` and `positions.list` for a Paper account.

### Staying connected

You read messages; the stream does the rest, for each socket on its own:

- **A new session for every connection**, because a ticket works once. It connects with the subprotocol `traderspost.v1` and the ticket,
  waits for `hello`, and subscribes. The market and the trading socket that connect together share one session request (it holds a ticket
  for each endpoint); a reconnect always opens a session of its own.
- **It notices a dead connection**: a `ping` every 20 seconds, and 60 seconds with nothing received end the socket and reconnect.
- **It renews the session** (about 15 minutes long) with `reauthorize` three minutes before it ends, using a new session's ticket, without
  dropping the socket. A renewal that fails is not asked again at once: the socket ends with its session and the reconnect opens the next.
- **It reconnects with a back-off**: before attempt `n` it waits `min(30 s, 1 s * 2^n)` plus up to a second of jitter, and starts again
  from the first wait only after a connection stayed up for 30 seconds. It never waits less than one second, even after a clean
  close, a `goodbye` of 0 ms or a `Retry-After` of 0, so a server that closes at once cannot make a tight loop. `goodbye.reconnect_after_ms`
  (with jitter) and the `Retry-After` of a refused session or handshake (seconds or a date, honored in full up to an hour) can only make the
  wait longer. Closing the stream ends a wait at once.
- **It tells you what it does**: every SDK reports a reconnect in its own messages, so a stream that cannot connect is never silent.

Delivery is at most once and there is no replay. After every reconnect the trading stream begins with new **snapshots** of orders and
positions: replace what you hold with a snapshot, do not merge it (a large state arrives in chunks that share a `seq`). Quotes have no
snapshots: the next quote replaces the last. Each order and position event carries a `seq` that rises by one for each account and stream,
so a `seq` that skips means you missed something: ask for new snapshots.

A `Notice` has `endpoint`, `kind`, `message` (a plain sentence, never a ticket or token) and, for a reconnect, `wait` (seconds) and `attempt`. Its `kind` is one of:

| `kind` | Means | The client |
|---|---|---|
| `:session_failed` | A new session could not be opened (the API was unreachable, or answered 5xx, 408 or 429). | Waits (for the `Retry-After` when there is one) and tries again. Any other 4xx raises from `each` instead: a repeat cannot fix it. |
| `:connect_failed` | The socket could not be opened or the handshake was refused (network, TLS, proxy, HTTP 503). | Waits (for the `Retry-After` when there is one) and tries again. A refusal of 4xx other than 408 and 429 raises from `each` instead. |
| `:renew_failed` | The session could not be renewed before it ends. | Tries again after 30 seconds, then 60, 120 and so on up to 5 minutes (longer when the API sent `Retry-After`, honored in full up to an hour), and reconnects when the session ends. A 4xx answer other than 408 and 429 stops the renewals. |
| `:silent` | Nothing arrived for `silence_limit` seconds (60). | Closes the socket and reconnects. |
| `:no_endpoint` | The session has no address for an endpoint `subscribe` added (no scope, or no account that carries orders and positions). `error` is a `ConfigurationError`. | Ends that endpoint; the other goes on. |
| `:reconnecting` | A reconnect is scheduled, `wait` seconds from now. `attempt` is its number, counted from 1 (it starts again at 1 after a connection that stayed up 30 seconds). `error` is what failed, when a session could not be opened: a failing token provider's own exception is its `cause`. | Reconnects. Subscriptions are sent again; a trading socket gets new snapshots. |

A `Closed` has `endpoint`, `code`, `reason` and `action` (`:reconnect`, `:stop` for a `4410` with nothing subscribed, or `:fatal` for `4400`, `4403` and `4409`).

After `access.changed` the stream goes on with the accounts that are left, and an account that comes back must be subscribed again with `stream.subscribe`.

### Close codes and refusals

| Close | Means | The stream |
|---|---|---|
| `4403` | access removed (a revoked token, a lost scope) | stops with an error, no retry |
| `4400` | protocol error | stops with an error, no retry |
| `4410` | idle: nothing subscribed, or no ping answered | reconnects while you have a subscription there; otherwise ends that endpoint (a new subscribe opens it again, unless it was the last one and the stream has ended) |
| `4409` | a newer connection of yours replaced this one | stops with an error (both endpoints, when one stream carries both), unless you ask to reconnect: two programs that share a token would otherwise replace each other for ever |
| any other (`1006`, `4401`, `4408`, `4429`, `4500`, `4503`, `4509`...) | the connection ended | reconnects with the back-off, new session |

A session the API refuses with any 4xx but 408 and 429 (a revoked token, a missing scope, streaming not enabled, no streamable account),
and a WebSocket handshake refused with such a 4xx, end the stream with that error: asking again gets the same answer. A 429, a 5xx, a
refused connection and a lost one are waited out and tried again. The one exception is a handshake refused with `401` (an expired or used
ticket): it gets one more try with a fresh session, a second `401` in a row ends the stream, and a connection that reached `hello` gives the
retry back.

A subscription the server refuses (an `error` in answer to a subscribe) ends the stream with that error when it leaves nothing to watch: no
accepted and no pending subscription. While another subscription is live, the refusal arrives as a message and the stream goes on. Either way the
error says which subscription was refused.

Close `4403` and `4400` raise `TradersPost::StreamClosedError` from `each`, with `close_code` and `endpoint`. A refused session raises the API error of its status (an invalid token is an `AuthenticationError`; streaming not enabled for the account is a `ValidationError` with the code `streaming_not_available`). Close `4409` (a newer connection replaced this one) raises `TradersPost::StreamReplacedError`, a `StreamClosedError`, after the events before it, and ends both endpoints; pass `reconnect_replaced: true` to reconnect instead. Close `4410` (idle) reconnects an endpoint that has a subscription; one with none ends, and a new `subscribe` opens it again while the other endpoint keeps the stream running. When it was the last one the stream has ended: build a new one. A subscription the server refuses is an `ErrorMessage` while another one is accepted or waiting for its answer; when none is left, `each` raises `TradersPost::StreamSubscriptionRefusedError` (a `StreamClosedError` whose `subscription_id` names it, such as `m1`, with no `close_code`) after that message.

### Slow readers

Quotes are conflated by design: you get the latest quote of a symbol, not every tick (ticks of one symbol within about 16 ms arrive as the
latest, and `min_interval_ms` paces them further). Between the socket and your code there is a bounded queue of 1000 messages.
Orders, positions and snapshots are never dropped silently. A reader that stays far behind is handled by the server, which sends only the latest quote
of each symbol and, at a backlog of about 2 MiB, closes the socket with `4509`; the stream reconnects and the snapshots bring you up to date.

Messages wait in a queue of `buffer:` events (1000). With the default `overflow: :block`, a full queue stops the socket from being read, so a consumer that cannot keep up is closed by the server with `4509` and the stream reconnects and recovers from the snapshots; with `overflow: :drop_oldest` the oldest queued quote is dropped instead, and `stream.dropped` counts them; orders, positions and other messages are never dropped, so a queue full of them blocks. Do slow work in another thread or queue, not in the `each` block.

### Closing

Close the stream when you are done: it closes the sockets, ends every wait and releases its tasks or threads. Closing it twice
is safe. The SDK never writes a ticket or a token to an error message, a message or a log.

`stream.stop` (alias `close`) ends every socket and thread. It is safe from any thread (from a signal handler, start a thread to call it). Leaving the `each` block (`break`, an exception) stops the stream too. A stream runs once: build a new one with `client.stream` to start again. `stop` waits up to one second for a `token_provider:` or session request still running, sends it `Thread#kill` and returns. Ruby code ends there. A request waiting in libcurl (the session request, or an OAuth refresh) cannot be interrupted: its thread ends when the request does, by its `timeout:` (30 seconds by default) at the latest, without using the answer, and a program that exits meanwhile waits for it. Run a token refresh in a thread of its own, as the token example under "Sign in with OAuth" does, so that neither this nor the end of the program cuts it off.

### Options and tests

Other options: `ping_interval:`, `silence_limit:`, `renew_before:`, `max_attempts:` (consecutive failed reconnects before `TradersPost::ConnectionError`, never by default), `connect_timeout:`. The stream uses the client's `ca_file:`, which you can override per stream; the sockets go through the client's `proxy:` (`http://[user:password@]host:port`) with an HTTP CONNECT tunnel, and `proxy:` can be passed per stream. `gateway_url:` (never read from the environment) makes the stream connect to another gateway than the one a session names, as in the client options (a path on it is kept in front of the stream path).

To test code that reads a stream without a network, pass `socket_factory:` (called with `(uri, ca_file:, connect_timeout:, proxy:)`, returns an IO), `clock:`, `wall_clock:`, `sleeper:` and `jitter:`, or build a stand-in for `client.stream` that returns an object with `each`.

A `Quote` holds what the broker sent in that message: any of `bid`, `ask`, `last` and `mark` can be `nil`, also after an earlier quote of the
symbol had it. Keep the last value you saw of each if you show all of them.

## Testing your code

Code that uses the SDK is tested without a network, at one of two levels:

- **Put a double in place of the client**, or of the one group of calls your code uses, and the test decides what each call answers.
- **Keep the real client and replace its transport**: `http_client:` receives each `Typhoeus::Request` and answers a `Typhoeus::Response`. The SDK's own code (decoding, errors, `retryable`, `outcome_unknown`) then
  runs against the answers you script, and nothing leaves the process.

Whichever you use, a good test double never reaches the network (a test needs no real token: any non-empty string builds a client); answers the
calls the test scripted and fails on any other, so a test never reaches the network by accident; and can answer a call with a failure built the way the
SDK builds one (a status, a code, `retry after`, the `retryable` and `outcome_unknown` advice), so the code that handles a failure is tested too. The SDK never retries, so a scripted failure is one call: a test of your own retry counts the calls itself.

Code that takes a client is tested without a network. Hand it a stand-in with the methods it calls:

```ruby
Strategy = Struct.new(:id, :name)
Page = Struct.new(:data)

def strategy_names(client)
  client.strategies.list(owned: true).data.map(&:name)
end

stand_in = Struct.new(:strategies).new(Struct.new(:list).new(Page.new([Strategy.new('s-1', 'Momentum')])))
strategy_names(stand_in) # => ["Momentum"]
```

To test a failure, make the stand-in raise an error you build, such as `TradersPost::NotFoundError.new('No such strategy', status: 404)`.

Or keep the real client and replace its HTTP layer with `http_client:`, which answers a `Typhoeus::Response`:

```ruby
http_client = lambda do |request|
  Typhoeus::Response.new(
    mock: true,
    code: 200,
    headers: { 'Content-Type' => 'application/json' },
    body: '{"id":"a1","name":"Wage Capital","status":"paid","timezone":"UTC","is_active":true}'
  )
end

client = TradersPost::Client.new('test-token', http_client: http_client)
client.account.get.name # => "Wage Capital"
```

To test against the real API, use a paper account and a token made with the **Paper trading** preset (see [Authentication](#authentication)).

## Safe trading

- **Preview a write before you send it.** An operation that can be previewed has a `preview` twin that changes nothing and answers
  what the write would do (`preview_create` next to `create`); see [Dry runs](#dry-runs).
- **Send your own idempotency key on every order you may repeat.** Every write carries an `Idempotency-Key`: a random one the client
  makes, or yours (`idempotency_key: 'signal-4711'`). The same key and the same request answer the first result and place nothing
  twice (the API keeps a key for 24 hours), so a program that restarts after an unknown outcome repeats the order with the key it
  used. A new call with a new key is a new order.
- **Decimal amounts (quantities, prices) are strings**, so nothing is rounded on the way; see [Decimals](#decimals).
- **Errors are `application/problem+json`** (RFC 9457) with a stable `code` (`error.code`): switch on it, never on
  the message.
- **Do not log webhook URLs or stream tickets.** The object you ask for holds the real value, and what your program logs is up to
  it. Anyone with a webhook URL can send signals to the strategy.
- **The SDK never retries a call.** It sends each call once; the `retryable` and `outcome_unknown` flags of an error are advice for you to act
  on, spelled as the language does (see [Retries and idempotency](#retries-and-idempotency)).

## Versioning

The SDK follows [semantic versioning](https://semver.org): a patch release never changes the API. While it is in preview (`0.x`) a
minor version may change the API, so pin the minor version you use; every release is listed in the releases of the repository. Pin it in your Gemfile: `gem 'traderspost', '~> 0.5.0'`.

The API it talks to is versioned in the path (`/v1`), and a new version of this SDK never changes what `/v1` does. `/v1` changes only
in ways that keep working code working: a new member in an answer and a new value of an enumeration are not breaking changes, so the SDK
reads them instead of failing.

Enums are plain strings: a value the API adds later is passed through, and the model keeps it and sends it back unchanged.

The public API is what this documentation describes: the client, its resources, the models and the errors. The classes of the generated plumbing are private constants.

`TradersPost::VERSION` is the version of the gem.

## Documentation

- [API reference and guides](https://docs.traderspost.io)
- [The `tp` command line](https://github.com/TradersPost/traderspost-cli), for the same API from a terminal

## Licence

Licensed under the [Apache License 2.0](LICENSE).

## About this repository

Most of it is generated by a pinned OpenAPI Generator from the API description and is rewritten on every sync: do not edit
generated files by hand, because a sync replaces them. It is kept in step with the API by pull requests from the TradersPost
team. Report a problem with this SDK by [opening an issue](../../issues); for the API or your account, contact TradersPost support. Security problems: see [SECURITY.md](SECURITY.md).
