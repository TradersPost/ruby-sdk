# frozen_string_literal: true

module TradersPost
  # The root of every error this gem raises, so `rescue TradersPost::Error` catches all of them.
  #
  # An answer of the API (a non-2xx status) raises the subclass of its status, with:
  #
  # - `status`: the HTTP status;
  # - `code`: the API's stable problem code (`not_found`, `validation_failed`, `rate_limited`, ...). Switch on this, not on the message;
  # - `message`: the problem's `detail` (its `title` when there is none);
  # - `problem`: the whole `application/problem+json` body as a {Problem};
  # - `request_id`: the id to quote to support;
  # - `retry_after`: seconds the API asked to wait, or nil;
  # - `headers`: the response headers.
  #
  # The message never carries headers or the body, so logging an error is safe.
  class Error < StandardError
    attr_reader :status, :code, :problem, :request_id, :retry_after, :headers

    def initialize(message = nil, status: nil, code: nil, problem: nil, request_id: nil, retry_after: nil, headers: nil)
      super(message)
      @status = status
      @code = code
      @problem = problem
      @request_id = request_id
      @retry_after = retry_after
      @headers = headers || {}
    end

    # True when sending the same call again may succeed: the client already retries these, so it is the answer after the retries ran out.
    def retryable?
      false
    end

    def inspect
      "#<#{self.class.name} status=#{status.inspect} code=#{code.inspect} request_id=#{request_id.inspect} message=#{message.inspect}>"
    end
  end

  # 401: the token is missing, invalid, expired or revoked.
  class AuthenticationError < Error; end

  # 403 (the token lacks a scope) and 402 (the account's plan does not include the API or the call).
  class PermissionError < Error; end

  # 404: the resource does not exist on this account.
  class NotFoundError < Error; end

  # 409: the call conflicts with the state of the resource, or its Idempotency-Key is in use.
  class ConflictError < Error; end

  # 422: the request is invalid. `errors` has an entry per violation, each with a `field` and a `message`.
  class ValidationError < Error
    # A request this gem refused to send, or a model built with a value its schema does not allow: `status` is nil then.
    # @return [Array<ProblemErrorsInner>]
    def errors
      problem&.errors || []
    end
  end

  # 429: too many requests. `retry_after` says how long to wait.
  class RateLimitError < Error
    def retryable?
      true
    end
  end

  # 5xx: the API or a broker behind it failed.
  class ServerError < Error
    def retryable?
      [502, 503, 504].include?(status)
    end
  end

  # The API answered with a 2xx that this gem could not read (a body that is not the documented shape).
  class DecodeError < Error; end

  # No answer arrived: the host could not be reached or the connection broke.
  class ConnectionError < Error
    def retryable?
      true
    end
  end

  # No answer arrived within the `timeout`.
  class TimeoutError < ConnectionError; end
end
