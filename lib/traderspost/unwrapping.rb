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

    # A list given as an Array is sent as the comma separated string the API takes.
    def csv(value)
      value.is_a?(Array) ? value.join(',') : value
    end

    def written(outcome)
      raise Error, 'The API answered a preview to a call that was not a dry run.' if outcome.nil? || outcome.dry_run != false || outcome.result.nil?

      outcome.result
    end

    def previewed(outcome)
      raise Error, 'The API answered a result to a dry run.' if outcome.nil? || outcome.dry_run != true || outcome.preview.nil?

      outcome.preview
    end
  end
end
