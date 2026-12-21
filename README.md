# TradersPost Ruby SDK

The Ruby client for the [TradersPost API](https://docs.traderspost.io). Use it to
read and change your account, strategies, subscriptions, orders and positions from Ruby code.

| | |
|---|---|
| Package | gem `traderspost` (`require 'traderspost'`) |
| Requires | Ruby 3.1 or newer |
| API | `https://api.traderspost.io`, version 1 (`/v1`) |
| Status | **Preview.** Not published to RubyGems yet. |

## Install

Until the gem is published, add the repository to your `Gemfile`:

```ruby
gem 'traderspost', git: 'https://github.com/TradersPost/traderspost-ruby.git'
```

Or from a checkout: `gem build traderspost.gemspec && gem install traderspost-*.gem`.

**Ruby on macOS:** the Ruby that ships with macOS is 2.6, too old for this gem. Install a current one (`brew install ruby`, or a version manager such as mise or rbenv) and check `ruby -v` is 3.1 or newer.

**Streaming needs one more gem.** `client.stream` uses `websocket-driver`, which the gem does not install (a program that only calls the REST API never loads it, and a gem cannot declare an optional dependency). With Bundler, add this line to your `Gemfile` next to `traderspost`:

```ruby
gem 'websocket-driver', '~> 0.7'
```

Without Bundler: `gem install websocket-driver`. If it is missing, `client.stream` raises `TradersPost::StreamDependencyError` with this line in its message. The gem needs no other extra gem, `bigdecimal` included: decimals are strings and are never parsed.

## Authentication

Every call sends `Authorization: Bearer <token>`. A token is one of:

- a **personal API token**, made in your account settings, for your own account;
- an **OAuth access token**, which a trader's approval gives your app, for the accounts that approved it.

A token acts for one account and carries the scopes it was given. Live trading needs `write:trading:live`; the default scopes
cover reading, configuration and paper trading. Keep tokens out of source control: read them from the environment.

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

## The client

`TradersPost::Client.new(token)` is the entry point. It has one reader per group of the API (`account`, `strategies`, `orders`,
`connection_accounts`, ...) with one method per operation, named for what it does. Options are keyword arguments, and a keyword a
method does not have raises `TradersPost::InvalidArgumentError`:

```ruby
account = client.account.get
strategies = client.strategies.list(owned: true, limit: 50)
order = client.orders.create(
  'connection-account-id',
  TradersPost::CreateOrderInput.new(symbol: 'AAPL', side: 'buy', order_type: 'market', quantity: '10', time_in_force: 'day')
)
enabled = client.strategies.enable('strategy-id')
preview = client.strategies.preview_enable('strategy-id')
```

Requests and responses are the models of the gem (`TradersPost::StrategyList`, ...). Decimal amounts (quantities, prices) are
**strings**, so nothing is rounded on the way. Ids are strings too (a broker's order id is not always a UUID): pass a model's `id` back as it is. A member that is not set is left out of the request.

**Decimal inputs** take a String (`'0.1'`), a `BigDecimal` or an `Integer` and are sent as the exact plain decimal string (`BigDecimal('0.3')` is `"0.3"`, never `3.0e-1`; `-0` is `"0"`). A `Float` and a `NaN` or infinite `BigDecimal` raise `TradersPost::InvalidArgumentError`, because a Float has already lost digits. What the API answers keeps its decimals as Strings.

**Enums are plain strings** (`side: 'buy'`, `order_type: 'market'`): the gem has no constants for them, and a value the API adds later
is passed through, never refused: the model keeps the raw value and sends it back unchanged. The documentation of each parameter lists the allowed values (`order_by`: `name`, `newest_first`, `last_updated`).

**Lists** that the API takes as a comma separated string (`symbols`, `asset_classes`, `fields`) take an Array as well:
`client.quotes.list(account_id, %w[AAPL MSFT])`.

**Models** print what is set (`#<TradersPost::Strategy id="..." name="Momentum">`) and have `to_h` and `to_json`. A signal's `payload`
is the hash the API echoes (the webhook's camelCase keys); `signal.payload_attributes` has it with snake_case symbol keys, the style of
`SignalPayload`.

### The response around a result

`client.with_response` answers the same calls as a `TradersPost::Response`: `data` is the result, with `status`, `headers`,
`request_id`, `retry_after` and `idempotent_replayed?`.

```ruby
response = client.with_response.orders.create('connection-account-id', order)
puts response.data.id
puts 'replayed' if response.idempotent_replayed?
```

## Configuration

```ruby
client = TradersPost::Client.new(
  ENV.fetch('TRADERSPOST_TOKEN'),
  base_url: 'https://api.traderspost.io', # default
  timeout: 30,                            # seconds a call may take in total, default 30
  user_agent: 'my-app/1.0',               # appended to the User-Agent
  ca_file: '/etc/ssl/my-ca.pem',          # a private certificate authority
  proxy: 'http://proxy.internal:3128',    # an HTTP proxy
  gateway_url: 'wss://relay.internal:8443', # streams only: another gateway than the one a session names
  verify_ssl: true                        # false only for a test server
)
```

| Option | Default | |
|---|---|---|
| token (first argument) | `ENV['TRADERSPOST_TOKEN']` | A personal API token or an OAuth access token. Without one, `Client.new` raises `TradersPost::ConfigurationError`: an empty bearer is never sent. |
| `base_url:` | `https://api.traderspost.io` | Another host, for a test server. It is never read from the environment (only `TRADERSPOST_TOKEN` is), so a stray variable cannot send your token to another server. |
| `timeout:` | `30` | Seconds. A call that takes longer raises `TradersPost::TimeoutError`. |
| `user_agent:` | none | Added after `traderspost-ruby/<version>`. |
| `ca_file:`, `proxy:`, `verify_ssl:` | system trust store, none, `true` | A PEM bundle of authorities to trust, an HTTP proxy, and the switch of the TLS checks. A failed TLS check raises a `TradersPost::ConnectionError` that says so. |
| `gateway_url:` | the address each streaming session gives | Streams only: connect `client.stream` to another WebSocket gateway (`wss://relay.internal:8443`), for a staging or local gateway or a relay. Its scheme, host and port replace those of the session's address and the path is kept; `http` and `https` mean `ws` and `wss`. A value with a path, a query, credentials, no host or another scheme raises `TradersPost::ConfigurationError` at once (when the client is built, or `client.stream` with the option). It can be passed per stream: `client.stream(market: %w[AAPL], gateway_url: '...')`. The REST calls still go to `base_url`. The ticket is sent to that host: name only one you trust. |
| `http_client:` | Typhoeus | Anything that responds to `call(request)`: it takes a `Typhoeus::Request` and answers a `Typhoeus::Response`. See "Testing your code". |

A client keeps no state a call changes, so one instance can be shared by every thread. It holds no connection that needs closing.
The generated HTTP classes are private: there is no global configuration to change.

### Pagination

A list method answers one page. Its `list_all` twin (`client.strategies.list_all`, `client.subscriptions.list_all`, ...) takes the same
keywords and returns an `Enumerator` over the items of every page: it follows `next_cursor` for you and fetches the next page only when
it is asked for, so `first(10)` and `lazy` stop early. `limit:` sets the size of a page.

```ruby
client.strategies.list_all(owned: true, limit: 100).each do |strategy|
  puts strategy.name
end
```

### Per-call options

Every method takes a last keyword, `request_options:` (a `TradersPost::RequestOptions` or a Hash), for this call only:

| Key | Meaning |
|---|---|
| `timeout:` | Seconds this call may take in all, headers and body; replaces the client's `timeout:` (a call stalled on its body raises `TradersPost::TimeoutError`). |
| `idempotency_key:` | A write only: the key to send instead of a new one (the same as the `idempotency_key:` keyword). A read raises `TradersPost::InvalidArgumentError`. |
| `headers:` | Extra request headers, such as a trace id. `Authorization`, `Content-Type`, `Accept` and `Idempotency-Key` are never replaced. |
| `on_response:` | Called with the status, headers, request id and retry-after of the final answer, a success or an error answer (not a failure without an answer). |

```ruby
client.orders.create(account_id, order, request_options: { timeout: 5, headers: { 'X-Trace-Id' => trace_id },
                                                           on_response: ->(info) { puts "#{info.status} #{info.request_id}" } })
```

There is no `max_retries`: the gem never retries. Ruby has no cancellation handle for a call that blocks its thread: give it a `timeout:`, or run it under `Timeout.timeout` or in a thread you can kill.

## Dry runs

An operation that can be previewed comes as two methods. `enable` does the work and answers what it did; `preview_enable` sends the
same call with `dry_run=true`, changes nothing, and answers what would happen (a model of its own, such as
`TradersPost::StrategyTogglePreview`). A preview needs the same scopes as the write.

```ruby
preview = client.strategies.preview_enable('strategy-id')
preview.would_change.each { |strategy| puts "would enable #{strategy.name}" }

enabled = client.strategies.enable('strategy-id')
puts enabled.changed
```

## Errors

Every error the gem raises is a `TradersPost::Error`, in this tree:

```
Error
|- ApiError                  the API answered (any other status than the ones below: 405, 410, 413, ...)
|  |- ValidationError        400, 422 (`errors` lists each `field` and `message`)
|  |- AuthenticationError    401
|  |- PaymentRequiredError   402
|  |- PermissionError        403 (`required_scopes`)
|  |- NotFoundError          404
|  |- ConflictError          409
|  |- RateLimitError         429 (`retry_after`)
|  |- ServerError            5xx
|  `- DecodeError            a 2xx the gem cannot read
|- ConnectionError           no answer: refused, reset, DNS, TLS (`cause` keeps the reason)
|- TimeoutError              the deadline passed, in the headers or in the body (`cause` keeps the reason)
|- ConfigurationError        a bad option, base URL or gateway URL, or no token
|  `- StreamDependencyError  `client.stream` without the `websocket-driver` gem
|- StreamClosedError         a stream ended for good (`close_code`, `endpoint`): close 4403 or 4400
`- InvalidArgumentError      a value or keyword the gem refuses before sending anything (a `limit` above 100, an unknown keyword)
```

The models do not validate: the API does, and answers 422.

Each one has `status`, `code` (the API's stable problem code: `not_found`, `validation_failed`, `rate_limited`, ...), `message` (the problem's
`detail`), `problem` (the whole `application/problem+json` body as a `TradersPost::Problem`), `request_id`, `retry_after` (seconds as a Float, or
nil), `headers` (all of them), `body` (the raw body), `retryable?` and `outcome_unknown?` (advice only: see "The SDK never retries a call") and, for a write, `idempotency_key` (the key the call was sent with: see "The SDK never retries a call"). Switch on `code`, not on `message`.
The message never holds headers or the body, so it is safe to log; `body` and `headers` are there to read when you need them. An uncaught error prints its message, then its status, code and request id
(`(HTTP 404, not_found, request id 4f3c...)`, Ruby 3.2 and newer), so the id to quote to support is in the log. A keyword a method does not have
is an `InvalidArgumentError` that lists the valid ones: `client.tickers.list(q: 'AA')` says `unknown keyword :q for tickers.list; valid keywords: query:, exchange:, ... (did you mean query:?)`.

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

## Another environment (development and testing)

A customer-facing app gets production with no configuration: `TradersPost::Client.new(token)` never reads a URL from the environment, so a stray variable cannot send a token to another server. To use another environment, name it, in one of three ways:

1. Options: `base_url:` for the API and `gateway_url:` for the stream gateway.
2. `TradersPost::Client.from_env`, which you call on purpose, for development, tests and the CI of your own app. It reads `TRADERSPOST_TOKEN`, `TRADERSPOST_BASE_URL` and `TRADERSPOST_GATEWAY_URL` (and nothing else); an argument you pass wins over its variable, and an empty variable counts as unset.
3. A private certificate authority (a dev stack with its own CA): `ca_file:` takes a PEM bundle to trust, for the REST calls and for the stream socket both. It is tested against a local TLS server signed by a throwaway CA.

```ruby
dev = TradersPost::Client.new(ENV.fetch('DEV_TOKEN'), base_url: 'https://api.dev.example', gateway_url: 'wss://stream.dev.example', ca_file: 'dev-ca.pem')
dev = TradersPost::Client.from_env(ca_file: 'dev-ca.pem') # the URLs come from TRADERSPOST_BASE_URL and TRADERSPOST_GATEWAY_URL
```

## The SDK never retries a call

**The SDK sends each call once and never retries it: a failure raises an error and you decide what to do.** There is no retry option, no
backoff and no waiting for `Retry-After`. The error holds what you need: `status`, `code`, `headers` (all of them), `body` (the raw body),
`problem` (the parsed `application/problem+json`), `request_id`, `retry_after` (seconds as a Float, read from `Retry-After` as seconds or
as an HTTP date, nil without it) and, for a write, `idempotency_key`.

Every write (POST, PUT, PATCH, DELETE) is sent with an `Idempotency-Key`, a random UUID for each call, unless you pass your own with
`idempotency_key:`. A preview (`preview_*`, `dry_run=true`) changes nothing and is sent without one. A key is kept for 24 hours; the API
answers a repeated key with the first result and the header `Idempotent-Replayed: true` (`client.with_response` shows it).

After a timeout or a lost connection you cannot know whether an order was placed, and calling `orders.create` again makes a new key, so it
may place a second order. Repeat a write with the key of the error: the API then answers the first result if it was applied, and applies it
once if not. The same holds for `orders.modify`, `positions.close` and `close_all`.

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

**When `outcome_unknown?` is true the call may have been applied: read the state, or repeat it with the same idempotency key; never repeat it with a new key.** It is true only for a write (POST, PUT, PATCH, DELETE) that may have been applied and for which there is no definitive answer: a timeout or a lost connection after the request was sent, a body that stalled, a bare 502, 503 or 504 (a 503 without `Retry-After`, or with `outcome_unknown` or `Idempotency-Key-Kept: true`) and a 408. For an order or position write (placing, modifying or cancelling an order or all of them, closing a position or all of them) any 5xx, a 503 with `Retry-After` and a 408 leave the outcome unknown too. It is never true for a read, for another 4xx, or for a failure before the request was sent, and never together with `retryable?`.

`retryable?` is advice only. It is `true` where repeating the call cannot have an effect twice: for a read, after a 429, 502, 503 or 504 or
with no answer (a timeout too); for a write, only after a 429, after a 503 that carries `Retry-After` (and does not say `outcome_unknown` or
`Idempotency-Key-Kept: true`), and after a connection failure before the request was sent (host not found, connection refused, TLS
handshake). For the calls that reach a broker (placing, modifying or cancelling an order or all of them, closing a position or all of them, and their previews) it is
`true` only after a 429 or a failure before the request was sent. It is `false` for a write after a bare 502, 503 or 504, a timeout (also one
that cuts a body the API had begun to send) or a reset, because the call may have been applied: a missed order is better than a duplicate
one. Read the state, then decide. Any other 4xx is not worth repeating.

## Streaming

`client.stream` follows quotes, orders and positions in real time over the two WebSocket endpoints of the API (see [Streaming](https://docs.traderspost.io/docs/developer-resources/public-api-streaming) for the protocol). It needs one extra gem, `websocket-driver`, which the REST client does not use: add `gem 'websocket-driver', '~> 0.7'` to your `Gemfile` (see [Install](#install)). Without it, `client.stream` raises `TradersPost::StreamDependencyError`, whose message names that line.

A **TradersPost Paper** account is an account like any other, but it streams quotes only, not orders or positions: those need a broker account that streams (a broker's own paper account works), or REST polling (`orders.list`, `positions.list`). A token whose only streamable account is a Paper account gets a market-only session: `accounts` lists the Paper account (`channels: ["quotes"]`) and there is no trading endpoint, so `client.stream(market: { symbols: %w[AAPL], accounts: 'all' })` delivers quotes tagged with the Paper account's id (name its `connection_account_id` instead of `'all'` to follow just that account). `sources` stay available to name TradersPost's own feeds (`massive`, `traderspost`), for example `client.stream(market: { sources: %w[massive] })`, which needs no account at all. Asking for `trading:` on a session without a trading endpoint (no `stream:trading` scope, or no account that carries orders and positions) raises `TradersPost::ConfigurationError` from `each`, naming the cause, and ends the whole stream, a `market:` socket in it included. A token with `stream:trading` only and nothing that streams orders or positions gets `422 no_streamable_accounts` ([Streaming](https://docs.traderspost.io/docs/developer-resources/public-api-streaming)).

```ruby
require 'traderspost'

client = TradersPost::Client.new(ENV.fetch('TRADERSPOST_TOKEN'))
stream = client.stream(market: %w[AAPL MSFT], trading: true)

trap('INT') { Thread.new { stream.stop } }

begin
  stream.each do |event|
    case event
    when TradersPost::Stream::Quote
      puts "#{event.symbol} bid #{event.bid} ask #{event.ask}"
    when TradersPost::Stream::OrderUpdate
      puts "order #{event.order&.id} #{event.event}"
    when TradersPost::Stream::Notice
      warn "#{event.endpoint}: #{event.message}"
    end
  end
rescue TradersPost::StreamClosedError => e
  abort "stream closed for good (#{e.close_code}): #{e.message}"
end
```

`market:` takes symbols (or `{ symbols:, sources:, accounts:, min_interval_ms: }`; `accounts:` is `'all'` or connection account ids; `sources:` alone is enough) and opens the market endpoint; `trading: true` (or `{ channels:, accounts:, asset_classes:, events: }`) opens the trading endpoint for orders and positions. Ask for one or both. The token needs the `stream:market` and `stream:trading` scopes.

`each` yields one struct per message: `Hello`, `Subscribed`, `Quote`, `OrderUpdate`, `PositionUpdate`, `Snapshot`, `AccountStatus`, `SourceStatus`, `AccessChanged`, `ErrorMessage`, `Goodbye` and the rest, all in `TradersPost::Stream`. Decimals are strings, as in REST. Each has `endpoint` (`:market` or `:trading`) and `raw`, the message as a Hash, so a field the gem does not know yet is still there. A message type the gem does not know arrives as `Unknown`, never as an error. `Notice` and `Closed` tell you what the client did. Without a block, `each` returns an `Enumerator`.

A `Notice` has `endpoint`, `kind`, `message` (a plain sentence, never a ticket or token) and, for a reconnect, `wait` (seconds) and `attempt`. Its `kind` is one of:

| `kind` | Means | The client |
|---|---|---|
| `:session_failed` | A new session could not be opened (the API was unreachable, or answered 5xx, 408 or 429). | Waits (for the `Retry-After` when there is one) and tries again. Any other 4xx (a refused token or plan: 401, 402, 403, 422, 404, ...) raises from `each` instead: a repeat cannot fix it. |
| `:connect_failed` | The socket could not be opened or the handshake was refused (network, TLS, proxy, HTTP 503). | Waits (for the `Retry-After` when there is one) and tries again. A refusal of 4xx other than 408 and 429 raises from `each` instead; only a 401 gets one more try with a fresh session (a second one in a row raises, and the count starts again after a connection that reached `hello`). |
| `:renew_failed` | The session could not be renewed before it ends. | Tries again after 30 seconds, then 60, 120 and so on up to 5 minutes (longer when the API sent `Retry-After`, which is honored in full up to an hour), and reconnects when the session ends. A 4xx answer other than 408 and 429 stops the renewals. |
| `:silent` | Nothing arrived for `silence_limit` seconds (60). | Closes the socket and reconnects. |
| `:reconnecting` | A reconnect is scheduled, `wait` seconds from now. `attempt` is its number, counted from 1 (it starts again at 1 after a connection that stayed up 30 seconds). | Reconnects. Subscriptions are sent again; a trading socket gets new snapshots. |

A `Closed` has `endpoint`, `code`, `reason` and `action` (`:reconnect`, `:stop` for `4409` and `4410`, or `:fatal` for `4400` and `4403`).

**A streamed order is the REST `Order`.** An `order` message carries the complete order in the shape `GET /v1/connection-accounts/{id}/orders/{order_id}`
answers, so `OrderUpdate#order` is a `TradersPost::Order`, the very model `client.orders.get` returns: the same members (`quantity`, `filled_quantity`,
`limit_price`, `average_fill_price`, `status`, `legs` ...), with decimals as strings, and a `nil` member the broker did not report. Keep one code path for both.
`OrderUpdate#event` is what happened (`created`, `updated`, `partially_filled`, `filled`, `canceled`, `rejected`, `expired`, `replaced`), `#fill` the execution of a fill (`execution_id`, `quantity`, `price`),
and `#seq` rises by one per account and stream, so a gap in it means a missed message. `Snapshot#items` are `TradersPost::Order`s for the `orders` stream
and Hashes for `positions`. [Streaming](https://docs.traderspost.io/docs/developer-resources/public-api-streaming#example-frames) shows each frame with its Ruby object.

Change what you follow while it runs: `stream.subscribe(:market, %w[TSLA])` (or `stream.subscribe(:trading, channels: %w[orders])`) sends the subscription on the live socket within a fraction of a second, repeats it after every reconnect, and answers an id (`"m2"`). `stream.unsubscribe(id)` ends it; the subscriptions you started with are `"m1"` (market) and `"t1"` (trading). Both are safe from any thread, and `subscribe` raises `TradersPost::InvalidArgumentError` for an endpoint the stream was not built with.

The stream does the rest for you, on one thread for each endpoint:

* It opens a new session for every connection (a ticket works once), connects with the `traderspost.v1` subprotocol and the ticket as a bearer token, waits for `hello` and subscribes. After every reconnect it subscribes again.
* It pings every 20 seconds, drops a socket that has been silent for 60 seconds, and renews the session with `reauthorize` before it ends, without dropping the stream.
* It reconnects with an exponential back-off (1 second up to 30, plus jitter) that starts again only after a connection stayed up for 30 seconds. No reconnect comes sooner than one second after the last, also after a clean close or a close right after connecting. `goodbye.reconnect_after_ms` (with jitter) or the `Retry-After` of a refused session or handshake (in full, up to an hour) can only make the wait longer than the back-off. It wakes from any wait at once when you stop it.
* Each connection opens one session over HTTP, and the market and trading sockets of a stream that connect together share that one request; a renewal is one request per session, not repeated at once when it fails.
* Close `4403` (access removed) and `4400` (protocol error) raise `TradersPost::StreamClosedError` from `each`, with `close_code` and `endpoint`. A refused session raises the API error of its status (an invalid token is an `AuthenticationError`; streaming not enabled for the account is a `ValidationError` with the code `streaming_not_available`). Close `4410` (idle) and `4409` (a newer connection of yours replaced this one) end that endpoint without reconnecting, because two programs sharing a token would otherwise replace each other for ever: pass `reconnect_replaced: true` to reconnect after `4409`.

`stream.stop` (alias `close`) ends every socket and thread. It is safe from any thread (from a signal handler, start a thread to call it), and as many times as you like. Leaving the `each` block (`break`, an exception) stops the stream too. A stream runs once: build a new one with `client.stream` to start again.

Messages wait in a queue of `buffer:` events (1000). With the default `overflow: :block`, a full queue stops the socket from being read, so a consumer that cannot keep up is closed by the server with `4509` and the stream reconnects and recovers from the snapshots; with `overflow: :drop_oldest` the oldest queued message is dropped instead, and `stream.dropped` counts them. Do slow work in another thread or queue, not in the `each` block.

Other options: `ping_interval:`, `silence_limit:`, `renew_before:`, `max_attempts:` (consecutive failed reconnects before `TradersPost::ConnectionError`, never by default), `connect_timeout:`. The stream uses the client's `ca_file:` and `verify_ssl:`, which you can override per stream; the sockets go through the client's `proxy:` (`http://[user:password@]host:port`) with an HTTP CONNECT tunnel, and `proxy:` can be passed per stream. `gateway_url:` (never read from the environment) makes the stream connect to another gateway than the one a session names, as in the client options. A token or ticket is never written to an error message or a `Notice`.

To test code that reads a stream without a network, pass `socket_factory:` (called with `(uri, ca_file:, connect_timeout:, verify_ssl:, proxy:)`, returns an IO), `clock:`, `wall_clock:`, `sleeper:` and `jitter:`, or build a stand-in for `client.stream` that returns an object with `each`.

## Testing your code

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

Or keep the real client and replace its HTTP layer: `http_client:` receives each `Typhoeus::Request` and answers a `Typhoeus::Response`.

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

## Versioning

The gem follows [semantic versioning](https://semver.org). Until 1.0.0 a minor version may change the public API: pin it
(`gem 'traderspost', '~> 0.1.0'`). The public API is what this README describes: the client, its resources, the models and the errors.
The classes of the generated plumbing are private constants.

## Documentation

- [API reference and guides](https://docs.traderspost.io)
- [The `tp` command line](https://github.com/TradersPost/traderspost-cli), for the same API from a terminal

## Licence

Licensed under the [Apache License 2.0](LICENSE).

## About this repository

Most of it is generated by a pinned OpenAPI Generator from the API description and is rewritten on every sync: do not edit
generated files by hand, because a sync replaces them. It is kept in step with the API by pull requests from the TradersPost
team. Report a problem with this SDK by [opening an issue](../../issues); for the API or your account, contact TradersPost support. Security problems: see [SECURITY.md](SECURITY.md).
