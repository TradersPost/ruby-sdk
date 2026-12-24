# frozen_string_literal: true

require 'traderspost/keyword_hints'

module TradersPost
  # Takes the member the caller asked for out of the answer of a write that may be a dry run (`{ dry_run, result, preview }`): a write
  # answers `result`, a preview answers `preview`. Not part of the public API.
  module Unwrapping
    def self.included(resource)
      resource.extend(KeywordHints)
    end

    private

    # The body of a write that may be given as the positional argument (as `create` takes its input) or as `body:`.
    def one_body(input, body)
      raise InvalidArgumentError, 'pass the input once: as an argument or as body:' unless input.nil? || body.nil?

      input.nil? ? body : input
    end

    # A list given as an Array is sent as the comma separated string the API takes.
    def csv(value)
      value.is_a?(Array) ? value.join(',') : value
    end

    def written(outcome)
      unreadable_write!('The API answered a preview to a call that was not a dry run.') if outcome.nil? || outcome.dry_run != false || outcome.result.nil?

      outcome.result
    end

    # {#written} for a result with a secret (the address of a webhook): the answer to a repeated key leaves the secret out, and a
    # blank address must not be handed on as the new one. Decided by the missing address alone: a proxy may strip the header that
    # marks a replay.
    def written_secret(outcome)
      # asked before {#written}: a change with no result at all has no address either, and is no unreadable answer
      secret_not_replayed! if outcome && outcome.dry_run != true && outcome.result&.url.to_s.empty?

      written(outcome)
    end

    def secret_not_replayed!
      info = Thread.current[Transport::LAST_RESPONSE]
      applied = Thread.current[Transport::LAST_BODY]&.fetch(2) || Response.new(nil, info).idempotent_replayed?
      message = if applied
                  'The webhook address was already rotated with this idempotency key, and the answer to a repeated key leaves out the new address.'
                else
                  'The answer to the rotation had no webhook address.'
                end
      message = "#{message} Read it with strategies.get_webhook(id). Do not rotate again with a new key: that replaces the address again. " \
                "#{Transport::BODY_LEFT_OUT}"
      error = SecretNotReplayedError.new(message, status: info&.status, code: 'secret_not_replayed', request_id: info&.request_id,
                                                  retry_after: info&.retry_after, headers: info&.headers)
      error.idempotency_key = Thread.current[Transport::LAST_WRITE_KEY]
      raise error
    end

    # The write may have been applied: the error says so and keeps the key it was sent with.
    def unreadable_write!(message)
      info = Thread.current[Transport::LAST_RESPONSE]
      body, secret = Thread.current[Transport::LAST_BODY]
      message = "#{message} #{Transport::BODY_LEFT_OUT}" if secret
      error = DecodeError.new(message, status: info&.status, request_id: info&.request_id, retry_after: info&.retry_after,
                                       headers: info&.headers, body: body)
      error.outcome_unknown = true
      error.idempotency_key = Thread.current[Transport::LAST_WRITE_KEY]
      raise error
    end

    def previewed(outcome)
      raise Error, 'The API answered a result to a dry run.' if outcome.nil? || outcome.dry_run != true || outcome.preview.nil?

      outcome.preview
    end
  end
end
