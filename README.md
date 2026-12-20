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
nil), `headers` and `retryable?`. Switch on `code`, not on `message`. The message never holds headers or the body, so it is safe to log.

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

Every write (POST, PUT, PATCH, DELETE) is sent with an `Idempotency-Key`, a random UUID for each call. Pass your own with
`idempotency_key:` to make a call you repeat yourself safe too. All the attempts of one call carry the same key. A call is retried up to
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
