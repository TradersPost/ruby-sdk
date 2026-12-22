# Changelog

What changed in this SDK, newest first.

## Unreleased

### 2026-12-22 (API description 0cbb87a8ad0e)

**Breaking changes**

- PHP and Ruby: a stream with every subscription refused now ends: When the server refuses a subscription and no other one is accepted or waiting, the stream raises after the error message (`StopReason::SubscriptionRefused`, `StreamSubscriptionRefusedError`). While another is live it is only a message.
- Ruby: a replaced stream now raises StreamReplacedError: A stream closed with 4409 (replaced by a newer connection) used to end quietly. `each` now raises `TradersPost::StreamReplacedError` (a `StreamClosedError`), both endpoints end, and the `Closed` event's action is `:fatal`; `reconnect_replaced: true` still reconnects.

**New**

- Sign in with OAuth: the helpers for every step: Every SDK now has the OAuth authorization code flow with PKCE that the API supports: build the authorization request, read the redirect (state and issuer checked), trade the code for tokens, renew them, read the server's settings and register an app. Public apps and apps with a secret both work, scopes are typed, a refusal is an `OAuthError` with its code, status and wait, and every address must be `https`. The helpers need no token or client, and the SDK does not store or renew tokens for you.
- PHP and Ruby: one private CA option for the client, OAuth and streams: `caFile:` in PHP and `ca_file:` in Ruby now work on the client and the OAuth helpers, and streams trust it. A file that cannot be read is refused when the object is built; an empty value counts as unset.
- PHP and Ruby: a token provider for access tokens that change: A client takes a function that returns the current access token (`tokenProvider:`, `token_provider:`) in place of a fixed one, asked before every request and streaming session. A provider that fails sends nothing. A stream that never connected ends with the error; a connected one asks again.
- Positions have a current price; option positions and orders name their contract: A position now has `current_price`, null when the broker gives none. An option position has `underlying_symbol`, `strike_price`, `option_type` and `expiration_date`, and an option order and its legs add `underlying_symbol` and `strike_price`. All are null for anything that is not an option, and streamed orders and positions carry them too.

**Fixed**

- A short streaming session is not renewed in a tight loop: A session that ends sooner than the renewal lead, or a client clock that runs ahead, is renewed at half the time left and never sooner than ten seconds, instead of one session request after another.
- A write with no readable answer is marked as outcome unknown: An unreadable 2xx or a cancelled write raises an SDK error with its idempotency key and unknown outcome. A Ruby Interrupt keeps its class and answers idempotency_key and outcome_unknown?; a Java RuntimeException or Error carries them in a suppressed TradersPostException.
- A 409 idempotency_in_progress on a write is an unknown outcome: That answer does not say whether the first call was applied, so the error now reports outcome unknown and carries the key. Do not place the order again under a new key: with Retry-After, wait and repeat with the same key, otherwise read the state first.
- A null member of an order is left out of the request: A member set to null (`stopPrice: null`, `stop_price=None`, `SetStopPriceNull()`) was sent as null, so repeating an order with its idempotency key could be refused as a different request. Null members of order and position requests are no longer sent.
- PHP and Ruby: an empty id is refused before anything is sent: A call with an empty id now raises the invalid argument error instead of reaching another route. PHP also names a refused argument as its method does (`expirationDate`).
- PHP and Ruby: outcome unknown follows the answer, and a preview never is: A write whose error answer says `outcome_unknown` is marked unknown on any status, and is not advised as retryable. A preview (dry run) is never of unknown outcome, also in PHP after a 5xx or a lost connection.
- A slow consumer does not make a live stream look silent: A consumer that takes more than a minute over an event no longer makes the stream close a healthy socket as silent.
- The reconnect notice of a stream carries what failed: When a session or a connection cannot be opened, the reconnect notice now has the error itself, not only a sentence: a token provider's own error is reachable through it.
- A huge or negative Retry-After is read safely: A `Retry-After` is read as at most ten years, so a hostile number can no longer overflow a duration or fail the call, and a negative value is no advice at all. The error still carries the wait for you to read.
- Ruby: require works under Bundler on Ruby 4.0: The gem now declares `bigdecimal` and `logger`, so a project with only `traderspost` in its Gemfile loads it. The gem's home, changelog and issue links point to the repository it is published from.
- Ruby: modify takes its input like create, and to_json writes RFC 3339: Writes with a body, such as `orders.modify`, take it as a positional argument as well as `body:`. `method(...).parameters` shows the real parameters, and `to_json` of a model writes times as RFC 3339 with their fraction.
- The token provider examples never send a spent refresh token again: They forget the refresh token before they send it and keep the new tokens in memory before they store them, so a failed refresh or store never revokes the sign-in.
- TypeScript and Ruby: a token with a line break is never printed: A token that starts (TypeScript) or ends (Ruby) with a line break could appear in the error of the HTTP library. Ruby now trims a token and refuses one with a line break inside it; TypeScript refuses one that starts with a line break.

### 2026-12-21 (API description e01f41e68979)

**Breaking changes**

- A 400 raises BadRequestError: A 400 answer raises `TradersPost::BadRequestError`; a 422 still raises `TradersPost::ValidationError`. Rescue both when you handled 400 as a validation error before.
- The Ruby client has no switch to skip certificate checks: The `verify_ssl:` option of `TradersPost::Client` and of streams is gone, so the certificate is always verified. To reach a server with its own certificate authority, pass `ca_file:` with the authority's PEM bundle.
- Per-call headers the gem owns are refused: Naming `Authorization`, `Content-Type`, `Accept`, `User-Agent` or `Idempotency-Key` in the `headers:` of `request_options:` now raises `TradersPost::InvalidArgumentError` before anything is sent; it used to skip the header silently. An `idempotency_key:` on a preview is refused the same way.

**New**

- Install the SDK from its package registry: The README and the documentation now install the SDK from its registry (`pip install traderspost`, `npm install @traderspost/sdk`, `composer require traderspost/sdk`, `gem install traderspost`, `cargo add traderspost`, a Maven dependency on `io.traderspost:traderspost-sdk`, `dotnet add package TradersPost`, and `go get` for Go), instead of from a checkout of the repository.
- The Ruby examples are quickstart, dry run, environment and two streams: The repository ships `dry_run_order.rb`, `another_environment.rb`, `stream_quotes.rb` and `stream_orders.rb` next to the quick start, and CI checks that each one compiles.
- A gateway URL may have a path, kept as a prefix: A `gateway_url:` such as `wss://proxy.example/tp` is now accepted: its path goes in front of the stream path (`/tp/stream/market`), the way the path of `base_url:` does for REST calls. A trailing slash adds no second slash.

**Fixed**

- The description says a preview takes no Idempotency-Key: The description of the `dry_run` parameter and of the `Idempotency-Key` header now say that a preview changes nothing and reserves no key, so there is no key to send with it. The behaviour of the API and the SDK methods is unchanged.
- The Ruby SDK loads a model when it is first used: `require 'traderspost'` no longer reads the file of every model and API class, which halves the time it takes. The constants are the same.
- The Ruby SDK reads timestamps faster: Models read an ISO 8601 timestamp directly and only guess the format of text that is not one, which makes decoding a list of 1,000 orders about a third faster. The values are the same.

### 2026-12-21 (API description 9b82f676c0e3)

**New**

- TradersPost Paper accounts stream quotes: A TradersPost Paper account now streams quotes like any other account: it is listed in the session's accounts with the quotes channel, and its quotes arrive tagged with its id. With the market scope a session opens even when no account carries orders or positions, with only the market endpoint. Orders and positions still need a broker account that streams.

**Fixed**

- A missing trading endpoint is explained: Asking for orders or positions when the session has no trading endpoint now says why: the token lacks the trading scope or no account carries orders and positions. It used to blame only the scope.
- The READMEs match the code: The README of each SDK is corrected where it described something the code no longer does: supported versions, error classes, streaming helpers and links to the documentation.

