# Changelog

What changed in this SDK, newest first.

## Unreleased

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

