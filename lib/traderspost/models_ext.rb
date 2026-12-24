# frozen_string_literal: true

require 'json'

module TradersPost
  # What the generated models are given on load. Not part of the public API.
  module ModelExtensions
    # The members whose value is a secret: an address that accepts signals, a ticket that opens a stream. `to_s`, `inspect` and `pp`
    # mask them; the reader, `to_h` and `to_json` give them, since they are the data asked for.
    SECRETS = { 'TradersPost::WebhookUrl' => %i[url], 'TradersPost::StreamingEndpoint' => %i[ticket] }.freeze

    # The members that are set, by their wire names.
    # The times of the members are Time objects here, as the readers answer them; {#to_json} writes them as the API does.
    def to_h
      to_hash
    end

    # The members by their wire names, times as RFC 3339 with their fraction of a second.
    def to_json(*args)
      JSON.generate(wire(to_hash), *args)
    end

    # `#<TradersPost::Strategy id="..." name="Momentum">`: the members that are set, nothing else.
    def inspect
      members = self.class.acceptable_attribute_map.keys.filter_map do |name|
        value = public_send(name)
        next if value.nil?

        " #{name}=#{SECRETS[self.class.name]&.include?(name) ? '[hidden]' : value.inspect}"
      end

      "#<#{self.class.name}#{members.join}>"
    end

    private

    def wire(value)
      case value
      when Time then value.iso8601(value.subsec.zero? ? 0 : 6)
      when Hash then value.transform_values { |inner| wire(inner) }
      when Array then value.map { |inner| wire(inner) }
      else value
      end
    end
  end

  # Turns what the generated API methods refuse to send (a limit above its maximum, a required argument that is nil) into a
  # {InvalidArgumentError} with a readable message, so it is told apart from a mistake in the program.
  module ModelErrors
    REFUSALS = /\A(invalid value for|missing the required parameter|.+ cannot be nil|the character length|the array length)/i.freeze

    def self.translate
      yield
    rescue ArgumentError => e
      # an `on_response:` callback's own ArgumentError passes through, whatever it says
      raise if e.equal?(Thread.current[Transport::CALLBACK_RAISED]) || !REFUSALS.match?(e.message)

      raise InvalidArgumentError, clean(e.message)
    end

    def self.clean(message)
      message
        .gsub(/invalid value for "(?:opts\[:")?(\w+)(?:"\])?"(?: when calling [\w.]+)?,? ?/, '\1 ')
        .gsub(/ when calling [\w.]+/, '')
        .sub(/\.?\z/, '.')
    end
  end

  # Stands between a resource and the generated API class it calls, to turn the refusals of the generated code into {InvalidArgumentError}.
  class ApiShield
    def initialize(api)
      @api = api
    end

    def method_missing(name, *args, &block)
      return super unless @api.respond_to?(name)

      ModelErrors.translate { @api.public_send(name, *args, &block) }
    end

    def respond_to_missing?(name, include_private = false)
      @api.respond_to?(name, include_private) || super
    end
  end

  ApiModelBase.include(ModelExtensions)

  class ApiModelBase
    # The generated `to_s` prints every member of every nested model; this one is {ModelExtensions#inspect}, which masks secrets.
    remove_method :to_s

    def to_s
      inspect
    end
  end

  class Signal
    # The payload as the models take it: snake_case symbol keys (`order_type`, `limit_price`), whichever style the API echoed it in
    # (the webhook's camelCase `orderType`). Members the server added, such as `time`, are kept.
    #
    # @return [Hash{Symbol => Object}]
    def payload_attributes
      underscore(payload || {})
    end

    private

    def underscore(value)
      case value
      when Hash then value.to_h { |key, inner| [key.to_s.gsub(/([a-z0-9])([A-Z])/, '\1_\2').downcase.to_sym, underscore(inner)] }
      when Array then value.map { |inner| underscore(inner) }
      else value
      end
    end
  end
end
