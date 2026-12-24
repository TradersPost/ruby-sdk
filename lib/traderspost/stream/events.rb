# frozen_string_literal: true

require 'json'

module TradersPost
  class Stream
    # Every message of the stream is one of these structs. All have `endpoint` (`:market` or `:trading`) and `raw`, the message as the
    # server sent it (a Hash), so a field this gem does not know yet is still there. Decimals are Strings, as in the REST API.
    Hello = Struct.new(:endpoint, :ts, :session_id, :expires_at, :heartbeat_interval_ms, :limits, :accounts, :sources, :raw, keyword_init: true)
    Subscribed = Struct.new(:endpoint, :ts, :id, :subscription_id, :channels, :accounts, :sources, :rejected_symbols, :min_interval_ms, :raw, keyword_init: true)
    # A subscription the server ended has `subscription_id`. One that lost its accounts while it still waited to be sent has the
    # subscription's own `id` and no `subscription_id`.
    Unsubscribed = Struct.new(:endpoint, :ts, :id, :subscription_id, :raw, keyword_init: true)
    Modified = Struct.new(:endpoint, :ts, :id, :subscription_id, :raw, keyword_init: true)
    Reauthorized = Struct.new(:endpoint, :ts, :id, :expires_at, :raw, keyword_init: true)
    Pong = Struct.new(:endpoint, :ts, :id, :raw, keyword_init: true)
    # `source` has `connection_account_id`, `mode`, `broker_slug` and `platform_broker_slug` for an account, or `source` for a feed.
    Quote = Struct.new(:endpoint, :ts, :subscriptions, :source, :symbol, :asset_class, :bid, :ask, :last, :mark, :quoted_at, :status, :raw, keyword_init: true)
    # `order` is a {TradersPost::Order} (nil when the message could not be read as one: see `raw`), `fill` the execution, if any.
    OrderUpdate = Struct.new(:endpoint, :ts, :subscriptions, :connection_account_id, :mode, :broker_slug, :platform_broker_slug, :seq, :event, :order, :fill, :raw, keyword_init: true)
    # A position change, not a full position: `closed` is true once the position is flat, and `average_entry_price` is nil when the broker gives none.
    PositionUpdate = Struct.new(
      :endpoint, :ts, :subscriptions, :connection_account_id, :mode, :broker_slug, :platform_broker_slug, :seq,
      :symbol, :asset_class, :side, :quantity, :closed, :average_entry_price, :raw, keyword_init: true
    )
    # `items` are {TradersPost::Order}s for the `orders` stream and Hashes for `positions`. A large state comes in `parts`.
    Snapshot = Struct.new(
      :endpoint, :ts, :subscription_id, :connection_account_id, :mode, :broker_slug, :platform_broker_slug, :stream, :seq, :as_of, :reason, :part, :parts, :items, :raw,
      keyword_init: true
    )
    AccountStatus = Struct.new(:endpoint, :ts, :connection_account_id, :mode, :broker_slug, :platform_broker_slug, :channel, :state, :reason, :since, :raw, keyword_init: true)
    SourceStatus = Struct.new(:endpoint, :ts, :source, :channel, :state, :reason, :since, :raw, keyword_init: true)
    AccessChanged = Struct.new(:endpoint, :ts, :added, :removed, :grant_version, :raw, keyword_init: true)
    # The server refused a command; the socket stays open. Branch on `code`.
    ErrorMessage = Struct.new(:endpoint, :ts, :id, :code, :message, :errors, :raw, keyword_init: true)
    Goodbye = Struct.new(:endpoint, :ts, :reason, :reconnect_after_ms, :raw, keyword_init: true)
    # A message type this version of the gem does not know. Never an error.
    Unknown = Struct.new(:endpoint, :type, :raw, keyword_init: true)
    # Something the client did or noticed, in a plain sentence in `message` (never a ticket or a token). `kind` is one of:
    # - `:session_failed`: a new session (`POST /v1/streaming/sessions`) could not be opened; the client retries after a back-off;
    # - `:connect_failed`: the socket could not be opened (network, TLS, proxy) or the handshake was refused;
    # - `:renew_failed`: the session could not be renewed before it ends; the client tries again after at least 30 seconds, and reconnects if the session ends;
    # - `:silent`: nothing arrived for `silence_limit` seconds, so the socket is closed and a reconnect follows;
    # - `:no_endpoint`: the session has no address for an endpoint {Stream#subscribe} added, so that endpoint ends and the other goes on;
    # - `:reconnecting`: the client waits `wait` seconds and then connects again.
    # `wait` is the seconds before the next attempt and `attempt` its number, counted from 1 (the first reconnect after a connection that
    # stayed up is attempt 1, the next failed one 2, and so on); both are only set for `:reconnecting`.
    # `error` is what was raised, for `:session_failed`, `:renew_failed` and `:no_endpoint` (a {ConfigurationError}) and for the `:reconnecting` that follows a failure; its
    # `cause` is what a token provider raised.
    Notice = Struct.new(:endpoint, :kind, :message, :wait, :attempt, :error, keyword_init: true)
    # A socket ended. `action` is `:reconnect` (the client does it), `:stop` (idle with nothing subscribed) or
    # `:fatal` (access removed or a protocol error: the stream raises {StreamClosedError} next).
    Closed = Struct.new(:endpoint, :code, :reason, :action, keyword_init: true)

    # Turns one JSON message into its struct. Public for tests and for code that reads a recorded stream.
    module Parser
      module_function

      def parse(endpoint, text)
        raw = JSON.parse(text)
        return Unknown.new(endpoint: endpoint, type: nil, raw: raw) unless raw.is_a?(Hash) && raw['type'].is_a?(String)

        build(endpoint, raw['type'], raw)
      rescue JSON::ParserError
        Unknown.new(endpoint: endpoint, type: nil, raw: text)
      end

      def build(endpoint, type, raw)
        method = HANDLERS[type]
        method ? send(method, endpoint, raw) : Unknown.new(endpoint: endpoint, type: type, raw: raw)
      end

      HANDLERS = {
        'hello' => :hello, 'subscribed' => :subscribed, 'unsubscribed' => :unsubscribed, 'modified' => :modified,
        'reauthorized' => :reauthorized, 'pong' => :pong, 'quote' => :quote, 'order' => :order, 'position' => :position,
        'snapshot' => :snapshot, 'account.status' => :account_status, 'source.status' => :source_status,
        'access.changed' => :access_changed, 'error' => :error, 'goodbye' => :goodbye
      }.freeze

      def hello(endpoint, raw)
        Hello.new(endpoint: endpoint, ts: raw['ts'], session_id: raw['session_id'], expires_at: raw['expires_at'],
                  heartbeat_interval_ms: raw['heartbeat_interval_ms'], limits: raw['limits'], accounts: raw['accounts'] || [], sources: raw['sources'] || [], raw: raw)
      end

      def subscribed(endpoint, raw)
        Subscribed.new(endpoint: endpoint, ts: raw['ts'], id: raw['id'], subscription_id: raw['subscription_id'], channels: raw['channels'],
                       accounts: raw['accounts'] || [], sources: raw['sources'] || [], rejected_symbols: raw['rejected_symbols'] || [],
                       min_interval_ms: raw['min_interval_ms'], raw: raw)
      end

      def unsubscribed(endpoint, raw)
        Unsubscribed.new(endpoint: endpoint, ts: raw['ts'], id: raw['id'], subscription_id: raw['subscription_id'], raw: raw)
      end

      def modified(endpoint, raw)
        Modified.new(endpoint: endpoint, ts: raw['ts'], id: raw['id'], subscription_id: raw['subscription_id'], raw: raw)
      end

      def reauthorized(endpoint, raw)
        Reauthorized.new(endpoint: endpoint, ts: raw['ts'], id: raw['id'], expires_at: raw['expires_at'], raw: raw)
      end

      def pong(endpoint, raw)
        Pong.new(endpoint: endpoint, ts: raw['ts'], id: raw['id'], raw: raw)
      end

      def quote(endpoint, raw)
        data = raw['data'].is_a?(Hash) ? raw['data'] : {}
        Quote.new(endpoint: endpoint, ts: raw['ts'], subscriptions: raw['subscriptions'] || [], source: raw['source'], symbol: data['symbol'],
                  asset_class: data['asset_class'], bid: data['bid'], ask: data['ask'], last: data['last'], mark: data['mark'],
                  quoted_at: data['quoted_at'], status: data['status'], raw: raw)
      end

      def order(endpoint, raw)
        OrderUpdate.new(endpoint: endpoint, ts: raw['ts'], subscriptions: raw['subscriptions'] || [], connection_account_id: raw['connection_account_id'],
                        mode: raw['mode'], broker_slug: raw['broker_slug'], platform_broker_slug: raw['platform_broker_slug'], seq: raw['seq'],
                        event: raw['event'], order: model(raw['data']), fill: raw['fill'], raw: raw)
      end

      def position(endpoint, raw)
        data = raw['data'].is_a?(Hash) ? raw['data'] : {}
        PositionUpdate.new(endpoint: endpoint, ts: raw['ts'], subscriptions: raw['subscriptions'] || [], connection_account_id: raw['connection_account_id'],
                           mode: raw['mode'], broker_slug: raw['broker_slug'], platform_broker_slug: raw['platform_broker_slug'], seq: raw['seq'],
                           symbol: data['symbol'], asset_class: data['asset_class'], side: data['side'], quantity: data['quantity'],
                           closed: data['closed'], average_entry_price: data['average_entry_price'], raw: raw)
      end

      def snapshot(endpoint, raw)
        items = Array(raw['data']).map { |item| raw['stream'] == 'orders' ? model(item) : item }
        Snapshot.new(endpoint: endpoint, ts: raw['ts'], subscription_id: raw['subscription_id'], connection_account_id: raw['connection_account_id'],
                     mode: raw['mode'], broker_slug: raw['broker_slug'], platform_broker_slug: raw['platform_broker_slug'], stream: raw['stream'],
                     seq: raw['seq'], as_of: raw['as_of'], reason: raw['reason'], part: raw['part'], parts: raw['parts'], items: items, raw: raw)
      end

      def account_status(endpoint, raw)
        AccountStatus.new(endpoint: endpoint, ts: raw['ts'], connection_account_id: raw['connection_account_id'], mode: raw['mode'],
                          broker_slug: raw['broker_slug'], platform_broker_slug: raw['platform_broker_slug'], channel: raw['channel'],
                          state: raw['state'], reason: raw['reason'], since: raw['since'], raw: raw)
      end

      def source_status(endpoint, raw)
        SourceStatus.new(endpoint: endpoint, ts: raw['ts'], source: raw['source'], channel: raw['channel'], state: raw['state'],
                         reason: raw['reason'], since: raw['since'], raw: raw)
      end

      def access_changed(endpoint, raw)
        AccessChanged.new(endpoint: endpoint, ts: raw['ts'], added: raw['added'] || [], removed: raw['removed'] || [], grant_version: raw['grant_version'], raw: raw)
      end

      def error(endpoint, raw)
        ErrorMessage.new(endpoint: endpoint, ts: raw['ts'], id: raw['id'], code: raw['code'], message: raw['message'], errors: raw['errors'] || [], raw: raw)
      end

      def goodbye(endpoint, raw)
        Goodbye.new(endpoint: endpoint, ts: raw['ts'], reason: raw['reason'], reconnect_after_ms: raw['reconnect_after_ms'], raw: raw)
      end

      # The REST model of an order, read leniently; nil when the object is not one the model can hold.
      def model(data)
        return nil unless data.is_a?(Hash)

        TradersPost::Order.build_from_hash(JSON.parse(JSON.generate(data), symbolize_names: true))
      rescue StandardError
        nil
      end
    end
  end
end
