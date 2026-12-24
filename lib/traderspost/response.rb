# frozen_string_literal: true

module TradersPost
  # A result together with what the API said around it, from `client.with_response`:
  #
  #   response = client.with_response.orders.create(account_id, order)
  #   response.data                 # the Order
  #   response.idempotent_replayed? # true when the API answered a repeated key with the first result
  class Response
    # @return [Object] what the call returns without `with_response`
    attr_reader :data
    # @return [Integer] the HTTP status
    attr_reader :status
    # @return [Hash{String => String}] the response headers
    attr_reader :headers
    # @return [String, nil] the id of the request, to quote to support
    attr_reader :request_id
    # @return [Float, nil] seconds of `Retry-After`, when the answer had it
    attr_reader :retry_after

    def initialize(data, info)
      @data = data
      @status = info&.status
      @headers = info&.headers || {}
      @request_id = info&.request_id
      @retry_after = info&.retry_after
    end

    # True when the answer is the stored result of an earlier call with the same Idempotency-Key.
    def idempotent_replayed?
      @headers.any? { |name, value| name.to_s.casecmp?('idempotent-replayed') && Array(value).first.to_s.casecmp?('true') }
    end

    def inspect
      "#<#{self.class.name} status=#{status.inspect} request_id=#{request_id.inspect} data=#{data.inspect}>"
    end
  end

  # `client.with_response`: the client's resources, answering a {Response} instead of the bare result. Not part of the public API.
  class ResponseClient
    include RedactedJson

    def initialize(client, names)
      @resources = names.to_h { |name| [name, ResponseResource.new(client.public_send(name))] }
    end

    def method_missing(name, *args)
      return @resources.fetch(name) if args.empty? && @resources.key?(name)

      super
    end

    def respond_to_missing?(name, include_private = false)
      @resources.key?(name) || super
    end

    def inspect
      "#<#{self.class.name} resources=#{@resources.keys.inspect}>"
    end
  end

  class ResponseResource
    def initialize(resource)
      @resource = resource
    end

    def method_missing(name, *args, **options, &block)
      return super unless @resource.respond_to?(name)
      Thread.current[Transport::LAST_RESPONSE] = nil
      data = @resource.public_send(name, *args, **options, &block)
      # A `list_all` answers an enumerator, which makes its calls later: there is no one answer to report.
      return data if data.is_a?(Enumerator)

      Response.new(data, Thread.current[Transport::LAST_RESPONSE])
    end

    def respond_to_missing?(name, include_private = false)
      @resource.respond_to?(name, include_private) || super
    end
  end
end
