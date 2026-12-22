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

    # The write may have been applied: the error says so and keeps the key it was sent with.
    def unreadable_write!(message)
      info = Thread.current[Transport::LAST_RESPONSE]
      error = DecodeError.new(message, status: info&.status, request_id: info&.request_id)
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
