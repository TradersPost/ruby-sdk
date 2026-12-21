# frozen_string_literal: true

module TradersPost
  # Makes the error of a keyword a method does not have say which ones it has: `client.tickers.list(q: 'AA')` raises
  # `ArgumentError: unknown keyword :q for tickers.list; valid keywords: query:, exchange:, ... (did you mean query:?)`
  # instead of Ruby's bare `unknown keyword: :q`. Extended by every resource class; not part of the public API.
  module KeywordHints
    def self.extended(resource)
      resource.prepend(resource.const_set(:Hints, Module.new))
    end

    def method_added(name)
      super
      return unless public_method_defined?(name, false) && name != :initialize

      keywords = instance_method(name).parameters.select { |type, _| %i[key keyreq].include?(type) }.map(&:last)
      return if keywords.empty?

      group = self.name.to_s.split('::').last.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      self::Hints.send(:define_method, name) do |*arguments, **options, &block|
        unknown = options.keys - keywords
        raise KeywordHints.error(group, name, unknown, keywords) unless unknown.empty?

        super(*arguments, **options, &block)
      end
    end

    def self.error(group, method, unknown, valid)
      names = unknown.map { |key| ":#{key}" }.join(', ')
      guesses = unknown.filter_map { |key| valid.find { |name| name.to_s.start_with?(key.to_s) || key.to_s.start_with?(name.to_s) } }
      hint = guesses.empty? ? '' : " (did you mean #{guesses.map { |name| "#{name}:" }.join(', ')}?)"
      InvalidArgumentError.new("unknown keyword #{names} for #{group}.#{method}; valid keywords: #{valid.map { |name| "#{name}:" }.join(', ')}#{hint}")
    end
  end
end
