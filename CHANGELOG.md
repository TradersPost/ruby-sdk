# Changelog

What changed in this SDK, newest first.

## Unreleased

### 2026-12-24 (API description 0cbb87a8ad0e)

**Breaking changes**

- A base URL with credentials, a query or a fragment is refused: The client, and the OAuth helpers for a query or a fragment, raise a configuration error instead of using such an address. Use an `http` or `https` address with a host; the token is the only credential sent.
- A 409 with no readable code leaves a write of unknown outcome: Such an answer may mean that the first call with this key is still running or was applied. Read the state, or repeat the call with the same idempotency key, never a new one.
- A success answer that holds no object is an error, on a read too: An empty, `null` or otherwise unusable 2xx body raises the SDK's error instead of being returned as an empty result. For a write the outcome is unknown.
- A per-call header the SDK owns, such as Host, is refused: Naming `Host` in the headers of a call (in Go, `X-Idempotency-Key` in `WithHeaders`) raises the invalid-argument error and sends nothing. For an idempotency key use the SDK's own option.
- A write the API calls unknown or kept is unknown on any status, 429 too: A write whose answer says `outcome_unknown: true` or carries `Idempotency-Key-Kept: true` is now of unknown outcome and not retryable on any status, a 429 included. Read the state, or repeat the call with the same idempotency key.
- The SDK no longer follows a redirect: An order, its idempotency key, the token and a stream ticket are never sent to another address: a 3xx is an error, on a REST call or a stream handshake. Turn redirects off in an HTTP client you pass yourself.
- The error your own HTTP client raised is no longer kept whole: It can quote the request, and with it your token. The message names its class; `cause` holds only the errno code in TypeScript, is not set for a failed write in Ruby, and `getPrevious()` is a `TransportError` in PHP, so match on the SDK's own error instead.
- A write your own HTTP client fails without an answer is of unknown outcome: Your HTTP client may have sent the request more than once, so the SDK no longer takes its error as proof that nothing was sent, and does not advise a retry. Read the state, or repeat the call with the same idempotency key, never a new one.
- A webhook rotation answered without the new URL raises secret_not_replayed: A repeated idempotency key leaves the new URL out of the answer, which could come back as a blank address or a decoding error. Read the URL with the get-webhook call and do not rotate again; in Swift, a `switch` over every `TradersPostError.Kind` needs `.secretNotReplayed`.
- A response callback that throws after a write raises an SDK error: The error keeps the idempotency key and says whether the write may have been applied; Ruby raises `CallbackError`. What the callback threw is the cause, except where the answer holds a secret, so catch the SDK's error rather than your own exception.
- Serialized sign-in values no longer hold the secrets: JSON of a token set, registered app or authorization request (Go: exchange and refresh params, also when printed) leaves out tokens, client secret and code verifier, and PHP hides them from `get_object_vars` too. Store these values yourself by reading each property.
- A token or header outside printable ASCII is refused before anything is sent: A token or user agent suffix with such a character is refused when the client is built, and an idempotency key or per-call header when the call is made, so a header is never dropped or cut and no error quotes the token.

**Fixed**

- A stream account id in upper case is accepted: The server compares ids exactly and answered `not_found`. The SDK now sends them in lower case.
- A stream waits as long as the server asks before it reconnects: The back-off no longer restarts at once when a server accepts and drops connections, and a `Retry-After` on a refused handshake or a short `goodbye` wait no longer shortens it.
- A call made inside a callback no longer takes the outer call's options: A call made from a response callback or a token provider could use the idempotency key, headers or timeout of the call it ran inside.
- Closing a stream no longer hangs on a slow server or token provider: Closing drops the socket or cancels the session request that is under way instead of waiting for it.
- A connection that never opens is not an unknown outcome: A write that timed out before its connection was open is reported as not sent, with the client the SDK builds. In Swift this is so on Apple platforms only.
- Declared dependency minimums are ones the SDK works with: Ruby needs `logger` 1.4.1 or later, Swift needs `swift-nio-ssl` 2.26.0 or later, and Rust raises several crate minimums in `Cargo.toml`.
- An id that is empty, "." or ".." is refused before anything is sent: Such an id would have made the call reach another route. The call now raises the invalid-argument error and sends nothing.
- Drop-oldest drops only quotes, never orders or positions: With no quote waiting the stream stops reading until there is room.
- Errors no longer carry an answer that holds a secret: An error about a success answer with a webhook URL, stream tickets or OAuth tokens has no body, and no message quotes the text of a successful answer. A refused gateway, proxy or redirect address is not repeated where it may hold a password.
- A session end that is past or unreadable schedules no renewal: The stream connects and reads, where it could ask for one new session after another or fail to connect.
- An idle close reconnects while something is subscribed: A stream closed with 4410 ended even though it still had a subscription, so its updates stopped. It now reconnects, and ends only when nothing is subscribed.
- Joining a connected stream no longer takes the whole stream down: A later subscribe to an endpoint the session has no address for ends only that subscription while another is live. A token provider that fails for a joining endpoint is asked again.
- A write is called not sent only when that is certain: Where the HTTP library cannot show that the request never left, for example when a reused connection dies and the second attempt cannot connect, the outcome is now unknown and the write is not advised as retryable. This covers Swift on Linux, where a write with no answer is always unknown.
- A null you set to clear a setting is sent: An explicit null was dropped in some cases, such as a nullable enum in C# or a change read from JSON in Go and Java.
- OAuth calls of the default client open a new connection each time: The HTTP library could send a code or a refresh token twice over a connection that had died, which revokes the sign-in.
- A quotes subscription without symbols is refused at once: The server refuses it, with or without `sources`. The SDK now says so when the subscription is made or added.
- A stream stops asking for an account whose access was removed: After `access.changed`, or a `hello` that no longer lists an account, the account is taken out of the subscriptions that are sent again. Subscribe it again if it comes back.
- Ruby: a proxy that cannot work is refused when the client is built: A bad `proxy:` or `ca_file:` raises `ConfigurationError` without showing the password. REST and OAuth calls take any proxy libcurl takes, a stream an `http://` one only.
- Many subscriptions are no longer refused for arriving too fast: A stream sends 15 commands at once, then one every 125 ms, the pace the server accepts. A hundred subscriptions take about 11 seconds to start, and again after a reconnect.
- A stream survives a session answer or message it cannot read: A session call answered 408, cut off or unreadable is asked again or fails with the SDK's own error. A session answer, and in Ruby, TypeScript, C# and Java a message, over 1 MiB is no longer read into memory.
- A ping interval or silence limit of zero is refused: A zero or negative value could make a stream drop its connection over and over.
- New tokens are kept when the connection breaks after the answer: A token answer that arrived whole is used, so a rotated refresh token is not lost and you do not have to sign in again.
- An error answer that cannot be unpacked keeps its status: A compressed error body that cannot be unpacked no longer hides the status of the answer behind a connection or decoding failure. After a 5xx of that kind a write is of unknown outcome and not retryable, also with `Retry-After`.
- Printing a model no longer shows a webhook URL or a stream ticket: Debug and string output masks both. The properties, and in most languages their JSON, still hold the values, so do not log those.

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

