# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'time'

module TradersPost
  # What every call goes through: the generated HTTP client with an Idempotency-Key on each write, the retries the API invites and the
  # errors of {Error}. Not part of the public API: build a {Client} instead.
  class Transport < ApiClient
    WRITES = %w[POST PUT PATCH DELETE].freeze
    ADVISED_STATUSES = [429, 502, 503, 504].freeze
    # The thread-local key of the metadata of the last successful answer, read by {Client#with_response}.
    LAST_RESPONSE = :traderspost_last_response
    ResponseInfo = Struct.new(:status, :headers, :request_id, :retry_after)
    REQUEST_ID_HEADERS = %w[X-Request-Id Request-Id X-Correlation-Id].freeze
    UNTRUSTED = %i[ssl_cacert ssl_cacert_badfile ssl_certproblem peer_failed_verification].freeze

    def initialize(config, http_client:, user_agent:, proxy: nil)
      super(config)
      @http_client = http_client
      @proxy = proxy
      @user_agent = user_agent
      @default_headers['User-Agent'] = user_agent
    end

    # The generated method with the Idempotency-Key of a write and the errors added. A call is sent once: this class never retries, the
    # caller decides (see {Error#retryable?}, which is advice only).
    def call_api(http_method, path, opts = {})
      headers = (opts[:header_params] || {}).dup
      per_call = RequestOptions.build(opts[:request_options])

      write = WRITES.include?(http_method.to_s.upcase)
      broker_write = opts[:broker_write] == true
      # A preview (`dry_run=true`) changes nothing and needs no key, so none can be sent: it is refused like a read's.
      preview = opts[:query_params].is_a?(Hash) && opts[:query_params].any? { |name, value| name.to_s == 'dry_run' && value.to_s == 'true' }
      unless per_call.idempotency_key.nil? || (write && !preview)
        raise InvalidArgumentError, "idempotency_key: only goes with a write that is applied; a #{preview ? 'preview' : 'read'} has no Idempotency-Key"
      end

      given = headers.find { |name, _| name.to_s.casecmp?('idempotency-key') }
      headers[:'Idempotency-Key'] = per_call.idempotency_key.to_s if given.nil? && write && !preview && !per_call.idempotency_key.nil?
      given = headers.find { |name, _| name.to_s.casecmp?('idempotency-key') }
      headers[:'Idempotency-Key'] = SecureRandom.uuid if write && !preview && given.nil?
      key = (given ? given[1] : headers[:'Idempotency-Key']).to_s if write && !preview

      opts = opts.merge(header_params: headers)
      request = build_request(http_method, path, opts)
      per_call.apply(request)
      response = perform(request)
      # An answer cut by the timeout or a broken connection after its status line is no answer, whatever status it began with.
      status = incomplete?(response) ? 0 : response.code.to_i
      per_call.notify(response_info(response, status)) if status.positive?

      return decode(response, status, opts[:return_type]) if status.between?(200, 299)

      error = error_for(response, status)
      error.retryable, error.outcome_unknown = advise(error, response, write, broker_write, applies: write && !preview)
      raise error
    rescue Error => e
      e.idempotency_key ||= key if key
      raise
    end

    # The body of a write, with a BigDecimal or an Integer given for a decimal member as the exact decimal string (see {Decimals}).
    def object_to_http_body(model)
      super(Decimals.normalize(model))
    end

    def build_request(http_method, path, opts = {})
      request = super
      request.options[:proxy] = @proxy unless @proxy.nil?
      request
    end

    private

    def perform(request)
      @http_client ? @http_client.call(request) : request.run
    end

    def response_info(response, status)
      ResponseInfo.new(status, (response.headers || {}).to_h, header(response, 'X-Request-Id') || request_id(response), parse_retry_after(header(response, 'Retry-After')))
    end

    def decode(response, status, return_type)
      data = return_type ? deserialize(response, return_type) : nil

      Thread.current[LAST_RESPONSE] = ResponseInfo.new(status, (response.headers || {}).to_h, header(response, 'X-Request-Id'), parse_retry_after(header(response, 'Retry-After')))

      [data, status, response.headers]
    rescue StandardError => e
      raise if e.is_a?(Error)

      raise DecodeError.new("The answer could not be read: #{e.message[0, 200]}", status: status, request_id: header(response, 'X-Request-Id'))
    end

    # The advice of {Error#retryable?} and {Error#outcome_unknown?}, from one place (nothing here repeats a call): `[retryable, unknown]`,
    # never both true. A read may be repeated after a 429, a 502, 503 or 504 and any failure without an answer. A write only after a
    # 429, after a 503 that carries Retry-After and does not say the outcome is unknown or the key kept, and after a connection that
    # failed before the request was sent. `broker_write` (an order, a modification, a close) only after a 429 and a connection failure
    # before the request was sent. The outcome of a write that is applied (not a preview) is unknown when it may have been applied and
    # is not safe to repeat: no answer after the request was sent, a bare 502, 503 or 504, a 408; for an order or position write any 5xx (500 included, a 503 with Retry-After too) and a 408.
    def advise(error, response, write, broker_write, applies:)
      retryable = safe_to_repeat?(error, response, write, broker_write)
      unknown = applies && !retryable && (error.status.nil? ? !unsent?(response) : unknown_status?(error.status, broker_write))
      [retryable, unknown]
    end

    # A status that leaves a write's outcome unknown: 408, 502, 503 and 504; for an order or position write any 5xx too.
    def unknown_status?(status, broker_write)
      [408, 502, 503, 504].include?(status) || (broker_write && status >= 500)
    end

    def safe_to_repeat?(error, response, write, broker_write)
      return true if error.is_a?(RateLimitError)
      return error.status.nil? && unsent?(response) if broker_write
      return !write || unsent?(response) if error.status.nil?
      return false unless ADVISED_STATUSES.include?(error.status)
      return true unless write
      return false unless error.status == 503 && !error.retry_after.nil?

      body_hash(response)['outcome_unknown'] != true && header(response, 'Idempotency-Key-Kept').to_s.casecmp('true') != 0
    end

    # libcurl gave up before the answer was whole (a timeout, a reset, a stalled body), which a mocked response (no return code) never does.
    def incomplete?(response)
      !response.return_code.nil? && response.return_code != :ok
    end

    # The connection failed before anything was written: the host could not be resolved or reached, or the TLS handshake failed.
    def unsent?(response)
      %i[couldnt_resolve_host couldnt_resolve_proxy couldnt_connect ssl_connect_error ssl_cacert ssl_cacert_badfile
         ssl_certproblem ssl_cipher peer_failed_verification].include?(response.return_code)
    end

    def error_for(response, status)
      return connection_error(response) if status.zero?

      body = body_hash(response)
      problem = parse_problem(body)
      detail = [body['detail'], body['title'], body['message'], body['error']].find { |text| text.is_a?(String) && !text.empty? }
      code = body['code'].is_a?(String) ? body['code'] : nil

      error_class(status).new(
        detail || ["HTTP #{status}", response.status_message].compact.join(' ').strip,
        status: status,
        code: code,
        problem: problem,
        request_id: body['request_id'] || request_id(response),
        retry_after: parse_retry_after(header(response, 'Retry-After')),
        headers: (response.headers || {}).to_h,
        body: response.body.to_s
      )
    end

    def connection_error(response)
      error = if response.timed_out?
                TimeoutError.new('The request timed out.')
              else
                reason = response.return_message
                if UNTRUSTED.include?(response.return_code)
                  ConnectionError.new("TLS verification failed (#{reason}): pass ca_file: with the PEM bundle of your certificate authority.")
                else
                  ConnectionError.new(reason.nil? ? 'The API could not be reached.' : "The API could not be reached: #{reason}")
                end
              end
      error.return_code = response.return_code
      with_cause(error, response.return_message || response.return_code.to_s)
    end

    # The error with the libcurl reason as its `cause` (Ruby sets a cause only by raising inside a rescue).
    def with_cause(error, reason)
      raise IOError, reason
    rescue IOError
      begin
        raise error
      rescue Error => raised
        raised
      end
    end

    def error_class(status)
      case status
      when 401 then AuthenticationError
      when 402 then PaymentRequiredError
      when 403 then PermissionError
      when 404 then NotFoundError
      when 409 then ConflictError
      when 400 then BadRequestError
      when 422 then ValidationError
      when 429 then RateLimitError
      when 500..599 then ServerError
      else ApiError
      end
    end

    def body_hash(response)
      parsed = JSON.parse(response.body.to_s)
      parsed.is_a?(Hash) ? parsed : {}
    rescue JSON::ParserError
      {}
    end

    # The body as a {Problem}; nil when it is not one (a proxy's own error page, a body without the members a problem always has).
    def parse_problem(body)
      return nil if body.empty?

      Problem.build_from_hash(JSON.parse(JSON.generate(body), symbolize_names: true))
    rescue ArgumentError
      nil
    end

    def request_id(response)
      REQUEST_ID_HEADERS.each do |name|
        value = header(response, name)
        return value unless value.nil?
      end
      nil
    end

    def header(response, name)
      headers = response.headers
      return nil if headers.nil?

      found = headers.find { |key, _| key.to_s.casecmp?(name) }
      value = found && found[1]
      value.is_a?(Array) ? value.first : value
    end

    # Seconds (a Float), from delta-seconds or an HTTP date; nil when it is missing or cannot be read.
    def parse_retry_after(value)
      return nil if value.nil?

      seconds = Float(value, exception: false)
      seconds ||= begin
        Time.httpdate(value.to_s) - Time.now
      rescue ArgumentError
        nil
      end

      return nil if seconds.nil? || !seconds.finite? || seconds.negative?

      seconds.to_f
    end
  end
end
