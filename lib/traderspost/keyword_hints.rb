# frozen_string_literal: true

module TradersPost
  # Makes the error of a keyword a method does not have say which ones it has: `client.tickers.list(q: 'AA')` raises
  # `ArgumentError: unknown keyword :q for tickers.list; valid keywords: query:, exchange:, ... (did you mean query:?)`
  # instead of Ruby's bare `unknown keyword: :q`. Extended by every resource class; not part of the public API.
  module KeywordHints
    def self.extended(resource)
      resource.prepend(resource.const_set(:Hints, Module.new))
    end

    # Each method is wrapped by one with the same parameters (so `method(:modify).parameters` and an editor show them) that also takes
    # the unknown keywords, to name them.
    def method_added(name)
      super
      return unless public_method_defined?(name, false) && name != :initialize

      parameters = instance_method(name).parameters
      keywords = parameters.select { |type, _| %i[key keyreq].include?(type) }.map(&:last)
      return if keywords.empty?

      group = self.name.to_s.split('::').last.gsub(/([a-z\d])([A-Z])/, '\1_\2').downcase
      signature = parameters.filter_map do |type, parameter|
        case type
        when :req then parameter.to_s
        when :opt then "#{parameter} = nil"
        when :key then "#{parameter}: nil"
        when :keyreq then "#{parameter}:"
        end
      end
      # a keyword may be a reserved word (`end:`), which only the binding can read
      forwarded = parameters.filter_map do |type, parameter|
        case type
        when :req, :opt then parameter.to_s
        when :key, :keyreq then "#{parameter}: binding.local_variable_get(:#{parameter})"
        end
      end
      self::Hints.module_eval <<~RUBY, __FILE__, __LINE__ + 1
        def #{name}(#{signature.join(', ')}, **unknown_keywords)
          unless unknown_keywords.empty?
            raise KeywordHints.error(#{group.inspect}, :#{name}, unknown_keywords.keys, #{keywords.inspect})
          end

          super(#{forwarded.join(', ')})
        end
      RUBY
    end

    def self.error(group, method, unknown, valid)
      names = unknown.map { |key| ":#{key}" }.join(', ')
      guesses = unknown.filter_map { |key| valid.find { |name| name.to_s.start_with?(key.to_s) || key.to_s.start_with?(name.to_s) } }
      hint = guesses.empty? ? '' : " (did you mean #{guesses.map { |name| "#{name}:" }.join(', ')}?)"
      InvalidArgumentError.new("unknown keyword #{names} for #{group}.#{method}; valid keywords: #{valid.map { |name| "#{name}:" }.join(', ')}#{hint}")
    end
  end
end
