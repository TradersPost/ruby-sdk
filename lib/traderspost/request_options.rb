# frozen_string_literal: true

module TradersPost
  # What one call can set for itself, as the `request_options:` keyword of every method (a {RequestOptions} or a Hash with these keys):
  #
  #   client.orders.create(account_id, order, request_options: { timeout: 5, headers: { 'X-Trace-Id' => trace }, on_response: ->(info) { log(info.status) } })
  #
  # - `timeout`: seconds this call may take in all, headers and body, instead of the client's `timeout:` (finite, taken as 86400 at most);
  # - `idempotency_key`: a write only: the Idempotency-Key to send instead of a new one (a read refuses it with {InvalidArgumentError});
  #   the `idempotency_key:` keyword of a write is the same thing;
  # - `headers`: extra request headers, such as a trace id. `Authorization`, `Content-Type`, `Accept`, `User-Agent` and `Idempotency-Key` are the gem's (`user_agent:` of the client adds to the User-Agent):
  #   naming one raises {InvalidArgumentError} and nothing is sent (the idempotency key has its own option). Names, values and the
  #   idempotency key are printable ASCII: a line break or another character raises {InvalidArgumentError} too;
  # - `on_response`: called with the status, headers, request id and retry-after of the final answer (a success or an error answer, not
  #   a failure without an answer).
  #
  # There is no cancellation handle: a Ruby call blocks its thread, and `timeout:` (here or on the client) is the only way to bound
  # it. `Timeout.timeout` and `Thread#kill` do not cut a request of the default HTTP client short, since Ruby cannot interrupt libcurl
  # while it waits: they take effect when the request ends. The Timeout::Error around a write names no key and no outcome (see
  # {TradersPost::Error}).
  class RequestOptions < Struct.new(:timeout, :idempotency_key, :headers, :on_response, keyword_init: true) # rubocop:disable Style/StructInheritance
    HEADER_NAME = /\A[!#$%&'*+\-.^_`|~0-9A-Za-z]+\z/n.freeze
    private_constant :HEADER_NAME

    # The longest timeout a call is given, in seconds (a day): libcurl cannot take a much larger number.
    MAX_TIMEOUT = 86_400

    PROTECTED_HEADERS = %w[authorization content-type accept user-agent idempotency-key host].freeze
    private_constant :PROTECTED_HEADERS

    # Whether `value` can be a timeout: a finite, positive number. @api private
    def self.timeout?(value)
      value.is_a?(Numeric) && value.real? && value.positive? && value.to_f.finite?
    end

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
      raise InvalidArgumentError, 'timeout: must be a finite, positive number of seconds' unless timeout.nil? || self.class.timeout?(timeout)
      raise InvalidArgumentError, 'headers: must be a Hash' unless headers.nil? || headers.is_a?(Hash)

      # an HTTP field name is a token (RFC 9110): libcurl drops an empty one and sends others as they are
      raise InvalidArgumentError, 'headers: a header name is empty or has a character a header name cannot hold' unless (headers || {}).keys.all? { |name| HEADER_NAME.match?(name.to_s.b) }

      refused = (headers || {}).keys.find { |name| PROTECTED_HEADERS.include?(name.to_s.b.downcase) }
      raise InvalidArgumentError, "headers: #{refused} is set by the gem and cannot be replaced (the idempotency key has its own option)" unless refused.nil?

      raise InvalidArgumentError, 'on_response: must respond to #call' unless on_response.nil? || on_response.respond_to?(:call)
    end

    # The deadline and the extra headers, on the request about to be sent. @api private
    def apply(request)
      request.options[:timeout] = [timeout, MAX_TIMEOUT].min unless timeout.nil?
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
