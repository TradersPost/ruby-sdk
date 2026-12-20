# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'time'

module TradersPost
  # What every call goes through: the generated HTTP client with an Idempotency-Key on each write, the retries the API invites and the
  # errors of {Error}. Not part of the public API: build a {Client} instead.
  class Transport < ApiClient
    WRITES = %w[POST PUT PATCH DELETE].freeze
    RETRIED_STATUSES = [429, 502, 503, 504].freeze
    MAX_DELAY = 30.0
    # The thread-local key of the metadata of the last successful answer, read by {Client#with_response}.
    LAST_RESPONSE = :traderspost_last_response
    ResponseInfo = Struct.new(:status, :headers, :request_id, :retry_after)
    REQUEST_ID_HEADERS = %w[X-Request-Id Request-Id X-Correlation-Id].freeze
    UNTRUSTED = %i[ssl_cacert ssl_cacert_badfile ssl_certproblem peer_failed_verification].freeze

    def initialize(config, max_retries:, http_client:, user_agent:, sleeper: nil, proxy: nil)
      super(config)
      @max_retries = max_retries
      @http_client = http_client
      @sleeper = sleeper
      @proxy = proxy
      @user_agent = user_agent
      @default_headers['User-Agent'] = user_agent
    end

    # The generated method with the Idempotency-Key of a write, the retries and the errors added. The same key goes with every attempt
    # of a call, so a write that is retried is applied once.
    def call_api(http_method, path, opts = {})
      headers = (opts[:header_params] || {}).dup

      write = WRITES.include?(http_method.to_s.upcase)
      strict = opts[:strict_retry] == true

      # A preview (`dry_run=true`) changes nothing and needs no key, so none is sent.
      preview = opts[:query_params].is_a?(Hash) && opts[:query_params].any? { |name, value| name.to_s == 'dry_run' && value.to_s == 'true' }
      given = headers.find { |name, _| name.to_s.casecmp?('idempotency-key') }
      headers[:'Idempotency-Key'] = SecureRandom.uuid if write && !preview && given.nil?
      key = (given ? given[1] : headers[:'Idempotency-Key']).to_s if write && !preview

      opts = opts.merge(header_params: headers)
      attempt = 0

      loop do
        response = perform(build_request(http_method, path, opts))
        status = response.code.to_i

        return decode(response, status, opts[:return_type]) if status.between?(200, 299)

        error = error_for(response, status)

        raise error unless attempt < @max_retries && retry?(error, response, write, strict)

        pause(delay(error.retry_after, attempt))
        attempt += 1
      end
    rescue Error => e
      e.idempotency_key ||= key if key
      raise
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

    def decode(response, status, return_type)
      data = return_type ? deserialize(response, return_type) : nil

      Thread.current[LAST_RESPONSE] = ResponseInfo.new(status, (response.headers || {}).to_h, header(response, 'X-Request-Id'), parse_retry_after(header(response, 'Retry-After')))

      [data, status, response.headers]
    rescue StandardError => e
      raise if e.is_a?(Error)

      raise DecodeError.new("The answer could not be read: #{e.message[0, 200]}", status: status, request_id: header(response, 'X-Request-Id'))
    end

    # What is safe to send again. A read is retried after a 429, a 502, 503 or 504 and any connection error. A write is retried only
    # after a 429, after a 503 that carries Retry-After and does not say the outcome is unknown or the key kept, and after a connection
    # that failed before the request was sent: never after a bare 502, 503 or 504 or a timeout, which may have been applied.
    # `strict` (an order, a modification, a close) is retried after a 429 and a connection failure before the request was sent only.
    def retry?(error, response, write, strict)
      return true if error.is_a?(RateLimitError)
      return error.is_a?(ConnectionError) && unsent?(response) if strict
      return !write || unsent?(response) if error.is_a?(ConnectionError)
      return false unless RETRIED_STATUSES.include?(error.status)
      return true unless write
      return false unless error.status == 503 && !error.retry_after.nil?

      body_hash(response)['outcome_unknown'] != true && header(response, 'Idempotency-Key-Kept').to_s.casecmp('true') != 0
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
        headers: (response.headers || {}).to_h
      )
    end

    def connection_error(response)
      if response.timed_out?
        TimeoutError.new('The request timed out.')
      else
        reason = response.return_message
        return ConnectionError.new("TLS verification failed (#{reason}): pass ca_file: with your CA bundle, or verify_ssl: false for a test server.") if UNTRUSTED.include?(response.return_code)

        ConnectionError.new(reason.nil? ? 'The API could not be reached.' : "The API could not be reached: #{reason}")
      end
    end

    def error_class(status)
      case status
      when 401 then AuthenticationError
      when 402, 403 then PermissionError
      when 404 then NotFoundError
      when 409 then ConflictError
      when 422 then ValidationError
      when 429 then RateLimitError
      when 500..599 then ServerError
      else Error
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

    # Seconds, from a number of seconds or an HTTP date; nil when it is missing or cannot be read.
    def parse_retry_after(value)
      return nil if value.nil?

      seconds = Float(value, exception: false)
      seconds ||= begin
        Time.httpdate(value.to_s) - Time.now
      rescue ArgumentError
        nil
      end

      return nil if seconds.nil? || !seconds.finite? || seconds.negative?

      seconds.ceil
    end

    # Retry-After when the API sent it (at most 30 s), else an exponential backoff with jitter.
    def delay(retry_after, attempt)
      return [retry_after.to_f, MAX_DELAY].min unless retry_after.nil?

      [0.5 * (2**attempt), 8.0].min * (0.5 + (rand / 2))
    end

    def pause(seconds)
      @sleeper ? @sleeper.call(seconds) : sleep(seconds)
    end
  end
end
