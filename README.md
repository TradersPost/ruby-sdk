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
method does not have raises `ArgumentError`:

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
**strings**, so nothing is rounded on the way. Ids are strings too. A member that is not set is left out of the request.

**Enums are plain strings** (`side: 'buy'`, `order_type: 'market'`): the gem has no constants for them, and a value the API adds later
is passed through, never refused. The documentation of each parameter lists the allowed values (`order_by`: `name`, `newest_first`, `last_updated`).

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
  max_retries: 2,                         # default 2; 0 turns retries off
  user_agent: 'my-app/1.0',               # appended to the User-Agent
  ca_file: '/etc/ssl/my-ca.pem',          # a private certificate authority
  proxy: 'http://proxy.internal:3128',    # an HTTP proxy
  gateway_url: 'wss://relay.internal:8443', # streams only: another gateway than the one a session names
  verify_ssl: true                        # false only for a test server
)
```

| Option | Default | |
|---|---|---|
| token (first argument) | `ENV['TRADERSPOST_TOKEN']` | A personal API token or an OAuth access token. Without one, `Client.new` raises `ArgumentError`: an empty bearer is never sent. |
| `base_url:` | `ENV['TRADERSPOST_BASE_URL']`, else `https://api.traderspost.io` | Another host, for a test server. Set the variable to point every client of a process (the quick start included) at it. |
| `timeout:` | `30` | Seconds. A call that takes longer raises `TradersPost::TimeoutError` (after its retries). |
| `max_retries:` | `2` | See "Retries and idempotency". |
| `user_agent:` | none | Added after `traderspost-ruby/<version>`. |
| `ca_file:`, `proxy:`, `verify_ssl:` | system trust store, none, `true` | A PEM bundle of authorities to trust, an HTTP proxy, and the switch of the TLS checks. A failed TLS check raises a `TradersPost::ConnectionError` that says so. |
| `gateway_url:` | `ENV['TRADERSPOST_GATEWAY_URL']`, else the address each streaming session gives | Streams only: connect `client.stream` to another WebSocket gateway (`wss://relay.internal:8443`), for a staging or local gateway or a relay. Its scheme, host and port replace those of the session's address and the path is kept; `http` and `https` mean `ws` and `wss`. A value with a path, a query, credentials, no host or another scheme raises `ArgumentError` at once (when the client is built, or `client.stream` with the option). It can be passed per stream: `client.stream(market: %w[AAPL], gateway_url: '...')`. The REST calls still go to `base_url`. The ticket is sent to that host: name only one you trust. |
| `sleeper:` | `Kernel#sleep` | `->(seconds) { ... }`, called before each retry: a test passes one that does not sleep. |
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

Every error the gem raises is a `TradersPost::Error`. A call the API refused raises the subclass of its status:

| Status | Class |
|---|---|
| 401 | `TradersPost::AuthenticationError` |
| 402, 403 | `TradersPost::PermissionError` (the plan or a scope is missing) |
| 404 | `TradersPost::NotFoundError` |
| 409 | `TradersPost::ConflictError` |
| 422 | `TradersPost::ValidationError` (`errors` lists each `field` and `message`) |
| 429 | `TradersPost::RateLimitError` (`retry_after`) |
| 5xx | `TradersPost::ServerError` |
| no answer | `TradersPost::ConnectionError`, and `TradersPost::TimeoutError` for a timeout |
| a 2xx the gem cannot read | `TradersPost::DecodeError` |

The models do not validate: the API does, and answers 422. A call whose arguments the gem refuses before it sends anything (a `limit` above 100)
raises `TradersPost::ValidationError` too, with a readable message and no `status`.

Each one has `status`, `code` (the API's stable problem code: `not_found`, `validation_failed`, `rate_limited`, ...), `message` (the problem's
`detail`), `problem` (the whole `application/problem+json` body as a `TradersPost::Problem`), `request_id`, `retry_after` (seconds, or
nil), `headers`, `retryable?` and, for a write, `idempotency_key` (the key the call was sent with: see "Retries and idempotency"). Switch on `code`, not on `message`.
The message never holds headers or the body, so it is safe to log. An uncaught error prints its message, then its status, code and request id
(`(HTTP 404, not_found, request id 4f3c...)`, Ruby 3.2 and newer), so the id to quote to support is in the log. A keyword a method does not have
is an `ArgumentError` that lists the valid ones: `client.tickers.list(q: 'AA')` says `unknown keyword :q for tickers.list; valid keywords: query:, exchange:, ... (did you mean query:?)`.

```ruby
begin
  client.strategies.get('strategy-id')
rescue TradersPost::NotFoundError
  puts 'no such strategy'
rescue TradersPost::ValidationError => e
  e.errors.each { |violation| puts "#{violation.field}: #{violation.message}" }
rescue TradersPost::RateLimitError => e
  puts "slow down: retry in #{e.retry_after} s"
rescue TradersPost::Error => e
  puts "#{e.status} #{e.code}: #{e.message} (request #{e.request_id})"
end
```

## Retries and idempotency

Every write (POST, PUT, PATCH, DELETE) is sent with an `Idempotency-Key`, a random UUID for each call. A preview (`preview_*`, `dry_run=true`)
changes nothing and is sent without one. All the attempts of one call carry the same key, so the retries the gem makes are safe.

**A retry you make yourself is not safe unless it reuses the key.** After a timeout or a lost connection you cannot know whether an order
was placed. Calling `orders.create` again makes a new key, so it may place a second order. Either pass your own key and send it again,
or read it from the error, which carries the key the call used:

```ruby
key = SecureRandom.uuid
begin
  client.orders.create(account_id, order, idempotency_key: key)
rescue TradersPost::TimeoutError, TradersPost::ConnectionError => e
  # e.idempotency_key == key. The same key returns the first answer if the order was placed, and places it once if not.
  client.orders.create(account_id, order, idempotency_key: e.idempotency_key)
end
```

The same holds for `orders.modify`, `positions.close` and `close_all`. A key is kept for 24 hours; the API answers a repeated key with the first
result and the header `Idempotent-Replayed: true` (`client.with_response` shows it). Pass your own with
`idempotency_key:` to make a call you repeat yourself safe too. A call is retried up to
`max_retries` times, waiting for `Retry-After` when the API sends it (at most 30 s) and otherwise with an exponential backoff with jitter.

- A **read** is retried after a 429, a 502, 503 or 504, and after any connection error.
- A **write** is retried only after a 429, after a 503 that carries `Retry-After` (and does not say `outcome_unknown` or
  `Idempotency-Key-Kept: true`), and after a connection failure before the request was sent (host not found, connection refused, TLS
  handshake). It is never retried after a bare 502, a 503 without `Retry-After`, a 504 or a timeout, because the call may have been
  applied: a missed order is better than a duplicate one. Read the state, then decide.
- The calls that reach a broker (creating or modifying an order, closing a position or all of them, and their previews) are retried only
  after a 429 and a connection failure before the request was sent, with the same key: never after a 502, 503 or 504, a timeout or
  `outcome_unknown`.
- Any other 4xx is never retried.

## Streaming

`client.stream` follows quotes, orders and positions in real time over the two WebSocket endpoints of the API (see [Streaming](public-api-streaming.md) for the protocol). It needs one extra gem, `websocket-driver`, which the REST client does not use: add `gem 'websocket-driver', '~> 0.7'` to your `Gemfile` (see [Install](#install)). Without it, `client.stream` raises `TradersPost::StreamDependencyError`, whose message names that line.

A **TradersPost Paper** account cannot stream: it is not in the session's accounts, and the REST routes are the way to follow it (poll `orders.list` and `positions.list`). Use a broker's own paper account to stream. A token whose account has no streamable account gets `422 no_streamable_accounts` ([Streaming](public-api-streaming.md)).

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

`market:` takes symbols (or `{ symbols:, sources:, accounts:, min_interval_ms: }`) and opens the market endpoint; `trading: true` (or `{ channels:, accounts:, asset_classes:, events: }`) opens the trading endpoint for orders and positions. Ask for one or both. The token needs the `stream:market` and `stream:trading` scopes.

`each` yields one struct per message: `Hello`, `Subscribed`, `Quote`, `OrderUpdate`, `PositionUpdate`, `Snapshot`, `AccountStatus`, `SourceStatus`, `AccessChanged`, `ErrorMessage`, `Goodbye` and the rest, all in `TradersPost::Stream`. Decimals are strings, as in REST. Each has `endpoint` (`:market` or `:trading`) and `raw`, the message as a Hash, so a field the gem does not know yet is still there. A message type the gem does not know arrives as `Unknown`, never as an error. `Notice` and `Closed` tell you what the client did. Without a block, `each` returns an `Enumerator`.

A `Notice` has `endpoint`, `kind`, `message` (a plain sentence, never a ticket or token) and, for a reconnect, `wait` (seconds) and `attempt`. Its `kind` is one of:

| `kind` | Means | The client |
|---|---|---|
| `:session_failed` | A new session could not be opened (the API was unreachable, or answered 5xx or 429). | Waits and tries again. A refused token (401, 403) or plan (402, 422) raises from `each` instead. |
| `:connect_failed` | The socket could not be opened or the handshake was refused (network, TLS, proxy, HTTP 503). | Waits (for the `Retry-After` when there is one) and tries again. |
| `:renew_failed` | The session could not be renewed before it ends. | Tries again in 30 seconds, and reconnects when the session ends. |
| `:silent` | Nothing arrived for `silence_limit` seconds (60). | Closes the socket and reconnects. |
| `:reconnecting` | A reconnect is scheduled, `wait` seconds from now. `attempt` is its number, counted from 1 (it starts again at 1 after a connection that stayed up 30 seconds). | Reconnects. Subscriptions are sent again; a trading socket gets new snapshots. |

A `Closed` has `endpoint`, `code`, `reason` and `action` (`:reconnect`, `:stop` for `4409` and `4410`, or `:fatal` for `4400` and `4403`).

**A streamed order is the REST `Order`.** An `order` message carries the complete order in the shape `GET /v1/connection-accounts/{id}/orders/{order_id}`
answers, so `OrderUpdate#order` is a `TradersPost::Order`, the very model `client.orders.get` returns: the same members (`quantity`, `filled_quantity`,
`limit_price`, `average_fill_price`, `status`, `legs` ...), with decimals as strings, and a `nil` member the broker did not report. Keep one code path for both.
`OrderUpdate#event` is what happened (`created`, `updated`, `partially_filled`, `filled`, `canceled`, `rejected`, `expired`, `replaced`), `#fill` the execution of a fill (`execution_id`, `quantity`, `price`),
and `#seq` rises by one per account and stream, so a gap in it means a missed message. `Snapshot#items` are `TradersPost::Order`s for the `orders` stream
and Hashes for `positions`. [Streaming](public-api-streaming.md#example-frames) shows each frame with its Ruby object.

Change what you follow while it runs: `stream.subscribe(:market, %w[TSLA])` (or `stream.subscribe(:trading, channels: %w[orders])`) sends the subscription on the live socket within a fraction of a second, repeats it after every reconnect, and answers an id (`"m2"`). `stream.unsubscribe(id)` ends it; the subscriptions you started with are `"m1"` (market) and `"t1"` (trading). Both are safe from any thread, and `subscribe` raises `ArgumentError` for an endpoint the stream was not built with.

The stream does the rest for you, on one thread for each endpoint:

* It opens a new session for every connection (a ticket works once), connects with the `traderspost.v1` subprotocol and the ticket as a bearer token, waits for `hello` and subscribes. After every reconnect it subscribes again.
* It pings every 20 seconds, drops a socket that has been silent for 60 seconds, and renews the session with `reauthorize` before it ends, without dropping the stream.
* It reconnects with an exponential back-off (1 second up to 30, plus jitter), waits `goodbye.reconnect_after_ms` (with jitter) or the `Retry-After` of a refused handshake when the server sends one, and wakes from any wait at once when you stop it.
* Close `4403` (access removed) and `4400` (protocol error) raise `TradersPost::StreamClosedError` from `each`, with `close_code` and `endpoint`. A refused session raises the API error of its status (an invalid token is an `AuthenticationError`; streaming not enabled for the account is a `ValidationError` with the code `streaming_not_available`). Close `4410` (idle) and `4409` (a newer connection of yours replaced this one) end that endpoint without reconnecting, because two programs sharing a token would otherwise replace each other for ever: pass `reconnect_replaced: true` to reconnect after `4409`.

`stream.stop` (alias `close`) ends every socket and thread. It is safe from any thread (from a signal handler, start a thread to call it), and as many times as you like. Leaving the `each` block (`break`, an exception) stops the stream too. A stream runs once: build a new one with `client.stream` to start again.

Messages wait in a queue of `buffer:` events (1000). With the default `overflow: :block`, a full queue stops the socket from being read, so a consumer that cannot keep up is closed by the server with `4509` and the stream reconnects and recovers from the snapshots; with `overflow: :drop_oldest` the oldest queued message is dropped instead, and `stream.dropped` counts them. Do slow work in another thread or queue, not in the `each` block.

Other options: `ping_interval:`, `silence_limit:`, `renew_before:`, `max_attempts:` (consecutive failed reconnects before `TradersPost::ConnectionError`, never by default), `connect_timeout:`. The stream uses the client's `ca_file:` and `verify_ssl:`, which you can override per stream; the sockets go through the client's `proxy:` (`http://[user:password@]host:port`) with an HTTP CONNECT tunnel, and `proxy:` can be passed per stream. `gateway_url:` (or `TRADERSPOST_GATEWAY_URL`) makes the stream connect to another gateway than the one a session names, as in the client options. A token or ticket is never written to an error message or a `Notice`.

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
