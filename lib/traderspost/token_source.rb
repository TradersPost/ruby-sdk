# frozen_string_literal: true

module TradersPost
  # The `token_provider:` of a client: asked for the current access token before every request, never cached. Not part of the public API.
  class TokenSource
    CONTROL = /[[:cntrl:]]/.freeze
    private_constant :CONTROL

    # Whether a token can be a header value.
    def self.sendable?(token)
      !CONTROL.match?(token)
    end

    def initialize(provider)
      @provider = provider
    end

    # @return [String]
    # @raise [TokenProviderError] when the provider raises or does not return a token: nothing was sent
    def token
      value = begin
        @provider.call
      rescue StandardError => e
        raise TokenProviderError, "The token provider failed (#{e.class.name || 'an error'}), so the call was not sent."
      end
      text = value.to_s.strip
      return text if value.is_a?(String) && !text.empty? && self.class.sendable?(text)

      raise TokenProviderError, 'The token provider did not return a token that can be sent, so the call was not sent.'
    end

    def inspect
      "#<#{self.class.name}>"
    end
  end

  # The `ca_file:` of the client and the OAuth helpers. Not part of the public API.
  module CaFile
    # @return [String, nil] nil when it is left out or empty
    # @raise [ConfigurationError] when the file cannot be read
    def self.check(path)
      return nil if path.nil? || path.to_s.strip.empty?
      raise ConfigurationError, "ca_file is not a file that can be read: #{path}" unless File.file?(path) && File.readable?(path)

      path.to_s
    end
  end
end
