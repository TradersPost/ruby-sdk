# frozen_string_literal: true

require 'json'

module TradersPost
  # The root of every error this gem raises, so `rescue TradersPost::Error` catches all of them.
  #
  #     Error                       (root)
  #     |- ApiError                 the API answered: status, code, problem, body, headers, request_id, retry_after
  #     |  |- BadRequestError       400
  #     |  |- ValidationError       422 (`errors` lists the refused fields)
  #     |  |- AuthenticationError   401
  #     |  |- PaymentRequiredError  402
  #     |  |- PermissionError       403 (`required_scopes`)
  #     |  |- NotFoundError         404
  #     |  |- ConflictError         409
  #     |  |- RateLimitError        429
  #     |  |- ServerError           5xx
  #     |  |- DecodeError           a 2xx this gem could not read
  #     |  `- SecretNotReplayedError  the change was applied, and the answer to a repeated key leaves its secret out
  #     |     (any other status raises ApiError itself: 405, 410, 413, ...)
  #     |- ConnectionError          no whole answer: refused, reset, cut off, DNS, TLS (`cause` and `return_code` keep the reason)
  #     |- TimeoutError             the deadline passed, in the headers or in the body
  #     |- CallbackError            the `on_response:` callback raised after a write the API answered
  #     |- ConfigurationError       a bad option, base URL or a missing token (nothing was sent)
  #     |  `- TokenProviderError    the `token_provider:` raised or returned no token (nothing was sent)
  #     `- InvalidArgumentError     a value the call refuses before sending it (nothing was sent)
  #
  # Every error answers:
  #
  # - `status`: the HTTP status, nil when there was no answer;
  # - `code`: the API's stable problem code (`not_found`, `validation_failed`, `rate_limited`, ...). Switch on this, not on the message;
  # - `message`: the problem's `detail` (its `title` when there is none);
  # - `problem`: the whole `application/problem+json` body as a {Problem};
  # - `request_id`: the id to quote to support;
  # - `retry_after`: seconds (a Float) the API asked to wait, from `Retry-After` as delta-seconds or an HTTP date, or nil;
  # - `body`: the raw body of the answer (a String, empty when there was none). The successful answer of `strategies.get_webhook`,
  #   `strategies.rotate_webhook` or `streaming.open` holds a secret, as those of the OAuth token and registration endpoints do: no error
  #   keeps it, and the message says it was left out;
  # - `headers`: all the response headers;
  # - `idempotency_key`: for a write, the Idempotency-Key the call was sent with, also when no answer came (a {TimeoutError}): repeat the
  #   call with `idempotency_key: error.idempotency_key` and the API applies it once. nil for a read;
  # - `retryable?` and `outcome_unknown?`: see below.
  #
  # **The gem never retries a call.** Every failure raises one of these and the caller decides what to do, with the facts above.
  #
  # An exception that is not a StandardError (`Interrupt`, a `SignalException`) and cuts off a write is raised as it is, and answers
  # `idempotency_key` and `outcome_unknown?` too (`e.respond_to?(:outcome_unknown?)`). `Timeout.timeout` without a class raises a
  # Timeout::Error of its own, which answers neither: treat it around a write as an unknown outcome (from Ruby 3.3 its `cause` has
  # them, on 3.1 nothing does). Pass your own `idempotency_key:`, or bound the call with `timeout:`.
  #
  # The message never carries headers or the body, so logging an error is safe. An uncaught error prints its status, code and request
  # id under the message (Ruby 3.2 and newer).
  class Error < StandardError
    attr_reader :status, :code, :problem, :request_id, :retry_after, :headers, :body
    # Set by the client when the failed call was a write.
    attr_accessor :idempotency_key
    # The libcurl reason of a {ConnectionError} or a {TimeoutError} (`:couldnt_connect`, `:operation_timedout`, ...), nil for the others.
    attr_accessor :return_code
    # Set by the client: the advice of {#retryable?}. @api private
    attr_writer :retryable
    # Set by the client: {#outcome_unknown?}. @api private
    attr_writer :outcome_unknown

    def initialize(message = nil, status: nil, code: nil, problem: nil, request_id: nil, retry_after: nil, headers: nil, body: nil)
      super(message)
      @status = status
      @code = code
      @problem = problem
      @request_id = request_id
      @retry_after = retry_after
      @headers = headers || {}
      @body = body.to_s
    end

    # Advice, not behavior: the gem never retries a call itself, the caller decides. True when sending the same call again is safe:
    # for a read, after a 429, 502, 503 or 504, or no answer at all (a timeout too). For a write, only after a 429, a 503 that carries
    # `Retry-After`, whose body could be read and says neither `outcome_unknown` nor `Idempotency-Key-Kept: true`, and a connection that failed before the
    # request was sent; for an order or a position (broker) write only after a 429 and a failure before the request was sent, never a 503.
    #
    # It is **false** for every write whose outcome is unknown (a bare 502, 503 or 504, a timeout, a reset, a body cut short), and for
    # every other 4xx. It is never true together with {#outcome_unknown?}.
    def retryable?
      @retryable == true
    end

    # True only for a write (POST, PUT, PATCH, DELETE) that may have been applied and for which there is no definitive answer: a timeout
    # or a lost connection after the request was sent, an error raised into the call, a 2xx that could not be read, a body that stalled, a bare 502, 503 or 504 (a 503 without `Retry-After`, or one
    # that says `outcome_unknown`), or a 408; and on any status when the answer says `outcome_unknown: true` or `Idempotency-Key-Kept: true`.
    # For an order or a position (broker) write any 5xx counts, a 500 and a 503 with `Retry-After` included: the API cannot tell whether
    # it reached the broker. For any write, so does a 5xx whose compressed body cannot be read.
    # Otherwise never for another 4xx. Never for a read, a preview (dry run) or a failure before the request was sent.
    # A write answered 409 `idempotency_in_progress` (its key is in progress or kept), or a 409 without a readable code, is unknown
    # too: it does not say whether the first call was applied.
    #
    # When it is true the call may have been applied: read the state, or repeat it with the same idempotency key
    # (`idempotency_key: error.idempotency_key`); never repeat it with a new key.
    def outcome_unknown?
      @outcome_unknown == true
    end

    # What Ruby prints for an uncaught error, after the message: the status, the code and the request id to quote to support.
    def detailed_message(highlight: false, **)
      # Ruby 3.1 has no `Exception#detailed_message` for `super` to call.
      base = defined?(super) ? super : message
      facts = []
      facts << "HTTP #{status}" if status
      facts << code.to_s if code
      facts << "request id #{request_id}" if request_id
      facts << "idempotency key #{idempotency_key}" if idempotency_key
      facts.empty? ? base : "#{base}\n(#{facts.join(', ')})"
    end

    def inspect
      "#<#{self.class.name} status=#{status.inspect} code=#{code.inspect} request_id=#{request_id.inspect} message=#{message.inspect}>"
    end
  end

  # The API answered with a status that is not a success. A status without a class of its own (405, 410, 413, ...) raises this class itself.
  class ApiError < Error; end

  # 400: the request is malformed (a cursor that is not one, a body that is not JSON).
  class BadRequestError < ApiError; end

  # 422: a value is refused. `errors` has an entry per violation, each with a `field` and a `message`; it is empty when the whole request is
  # refused (`order_refused`, `idempotency_key_reused`), so switch on `code`.
  class ValidationError < ApiError
    # @return [Array<ProblemError>]
    def errors
      problem&.errors || []
    end
  end

  # 401: the token is missing, invalid, expired or revoked.
  class AuthenticationError < ApiError; end

  # 402: the account's plan does not include the API or the call.
  class PaymentRequiredError < ApiError; end

  # 403: the token lacks a scope, or the call is not allowed.
  class PermissionError < ApiError
    # The scopes the call needs, when the API says so (`["write:trading:live"]`), else an empty Array.
    # @return [Array<String>]
    def required_scopes
      scopes = problem&.required_scopes
      if scopes.nil? && !body.empty?
        parsed = JSON.parse(body)
        scopes = parsed['required_scopes'] if parsed.is_a?(Hash)
      end
      Array(scopes).map(&:to_s)
    rescue JSON::ParserError
      []
    end
  end

  # 404: the resource does not exist on this account.
  class NotFoundError < ApiError; end

  # 409: the call conflicts with the state of the resource, or its Idempotency-Key is in use.
  class ConflictError < ApiError; end

  # 429: too many requests. `retry_after` says how long to wait.
  class RateLimitError < ApiError; end

  # 5xx: the API or a broker behind it failed.
  class ServerError < ApiError; end

  # The API answered with a 2xx that this gem could not read (a body that is not the documented shape).
  class DecodeError < ApiError; end

  # A write whose answer holds a secret (`strategies.rotate_webhook`) was answered without it, as the API answers a repeated idempotency
  # key. `code` is `secret_not_replayed`; the outcome is not unknown and nothing is to be retried: read the address with
  # `strategies.get_webhook`. The message says "already rotated" only when the answer does.
  class SecretNotReplayedError < ApiError; end

  # The `on_response:` callback raised after a write; `cause` is what it raised, except for `strategies.rotate_webhook` and
  # `streaming.open`, whose errors keep no cause (it can repeat a secret) and name its class in the message. The API had answered:
  # `status` and `outcome_unknown?` say what that answer means, and on an error status `code`, `problem` and `request_id` are the API's. After a read or a preview what the
  # callback raised passes through unchanged.
  class CallbackError < Error; end

  # No whole answer arrived (it may have begun): the host could not be reached or the connection broke. `cause` keeps libcurl's reason.
  # An error raised into a write (by an `http_client:`, `Thread#raise`) is named in the message and is not the cause.
  class ConnectionError < Error; end

  # No whole answer arrived within the `timeout`, in the headers or in the body. `cause` keeps the reason.
  class TimeoutError < Error; end

  # A bad option, a bad base URL or gateway URL, or no token: nothing was sent.
  class ConfigurationError < Error; end

  # The client's `token_provider:` raised, or returned something that is not a token: the call was not sent, so nothing was applied.
  # `cause` is what the provider raised. A stream that has been connected tries again after its back-off.
  class TokenProviderError < ConfigurationError; end

  # A value a call refuses before sending it (a required argument that is nil, a limit above its maximum, an unknown keyword): nothing was
  # sent.
  class InvalidArgumentError < Error; end
end
