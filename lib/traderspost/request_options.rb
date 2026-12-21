# frozen_string_literal: true

module TradersPost
  # What one call can set for itself, as the `request_options:` keyword of every method (a {RequestOptions} or a Hash with these keys):
  #
  #   client.orders.create(account_id, order, request_options: { timeout: 5, headers: { 'X-Trace-Id' => trace }, on_response: ->(info) { log(info.status) } })
  #
  # - `timeout`: seconds this call may take in all, headers and body, instead of the client's `timeout:`;
  # - `idempotency_key`: a write only: the Idempotency-Key to send instead of a new one (a read refuses it with {InvalidArgumentError});
  #   the `idempotency_key:` keyword of a write is the same thing;
  # - `headers`: extra request headers, such as a trace id. `Authorization`, `Content-Type`, `Accept`, `User-Agent` and `Idempotency-Key` are the gem's (`user_agent:` of the client adds to the User-Agent):
  #   naming one raises {InvalidArgumentError} and nothing is sent (the idempotency key has its own option);
  # - `on_response`: called with the status, headers, request id and retry-after of the final answer (a success or an error answer, not
  #   a failure without an answer).
  #
  # There is no cancellation handle: a Ruby call blocks its thread, so give it a `timeout:` (or use `Timeout.timeout` or `Thread#kill`
  # around it).
  class RequestOptions < Struct.new(:timeout, :idempotency_key, :headers, :on_response, keyword_init: true) # rubocop:disable Style/StructInheritance
    PROTECTED_HEADERS = %w[authorization content-type accept user-agent idempotency-key].freeze
    private_constant :PROTECTED_HEADERS

    # @param value [RequestOptions, Hash, nil]
    # @return [RequestOptions]
    # @raise [InvalidArgumentError] for an unknown key or a value of the wrong kind
    def self.build(value)
      options = case value
                when nil then new
                when RequestOptions then value
                when Hash
                  unknown = value.keys.map(&:to_sym) - members
                  raise InvalidArgumentError, "unknown request option #{unknown.map(&:inspect).join(', ')}; valid options: #{members.join(', ')}" unless unknown.empty?

                  new(**value.transform_keys(&:to_sym))
                else raise InvalidArgumentError, 'request_options: takes a TradersPost::RequestOptions or a Hash'
                end
      options.check
      options
    end

    # @api private
    def check
      raise InvalidArgumentError, 'timeout: must be a positive number of seconds' unless timeout.nil? || (timeout.is_a?(Numeric) && timeout.positive?)
      raise InvalidArgumentError, 'headers: must be a Hash' unless headers.nil? || headers.is_a?(Hash)

      refused = (headers || {}).keys.find { |name| PROTECTED_HEADERS.include?(name.to_s.downcase) }
      raise InvalidArgumentError, "headers: #{refused} is set by the gem and cannot be replaced (the idempotency key has its own option)" unless refused.nil?

      raise InvalidArgumentError, 'on_response: must respond to #call' unless on_response.nil? || on_response.respond_to?(:call)
    end

    # The deadline and the extra headers, on the request about to be sent. @api private
    def apply(request)
      request.options[:timeout] = timeout unless timeout.nil?
      (headers || {}).each do |name, value|
        request.options[:headers] = (request.options[:headers] || {}).merge(name.to_s => value.to_s)
      end
    end

    # @api private
    def notify(info)
      on_response&.call(info)
    end
  end
end
