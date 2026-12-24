# frozen_string_literal: true

require 'json'
require 'securerandom'
require 'time'

module TradersPost
  # What every call goes through: the generated HTTP client with an Idempotency-Key on each write and the errors of
  # {Error}. Not part of the public API: build a {Client} instead.
  class Transport < ApiClient
    include RedactedJson

    WRITES = %w[POST PUT PATCH DELETE].freeze
    ADVISED_STATUSES = [429, 502, 503, 504].freeze
    # The longest a connection may take to open.
    CONNECT_TIMEOUT_MS = 10_000
    # The thread-local key of what an `on_response:` callback raised and is passed on, so it is not read as a refusal of the gem's.
    CALLBACK_RAISED = :traderspost_callback_raised
    # The thread-local key of the metadata of the last successful answer, read by {Client#with_response}.
    LAST_RESPONSE = :traderspost_last_response
    # The thread-local key of the Idempotency-Key of the last write that was applied (not a preview), for {Unwrapping}.
    LAST_WRITE_KEY = :traderspost_last_write_key
    # The thread-local key of the body of that answer to a write, whether it was left out and, when it was, whether it says the change
    # was applied, for the errors of {Unwrapping}. Kept out of {ResponseInfo}, which callbacks are handed and may log.
    LAST_BODY = :traderspost_last_body
    # The operations whose successful answer holds a secret (the address of a webhook, the tickets of a stream): no error of a 2xx
    # keeps its body. Decided here, by operation, not by looking into the text.
    SECRET_ANSWERS = [%r{/v1/strategies/[^/]+/(?:webhook|rotate-webhook)\z}, %r{/v1/streaming/sessions\z}].freeze
    # What the message of such an error says.
    BODY_LEFT_OUT = 'The body is left out: it can hold a secret.'
    ResponseInfo = Struct.new(:status, :headers, :request_id, :retry_after)
    REQUEST_ID_HEADERS = %w[X-Request-Id Request-Id X-Correlation-Id].freeze
    UNTRUSTED = %i[ssl_cacert ssl_cacert_badfile ssl_certproblem peer_failed_verification].freeze
    # The libcurl return codes with which a request may not have left at all (see {#unsent?}).
    NEVER_SENT = (%i[operation_timedout couldnt_resolve_host couldnt_resolve_proxy couldnt_connect ssl_connect_error ssl_cipher] + UNTRUSTED).freeze

    # A `Retry-After` in seconds, from delta-seconds or an HTTP date after `now`; nil when it is neither. @api private
    def self.retry_after_seconds(value, now = Time.now)
      return nil if value.nil?

      seconds = Float(value, exception: false)
      seconds ||= begin
        Time.httpdate(value.to_s) - now
      rescue ArgumentError
        nil
      end

      return nil if seconds.nil? || seconds.to_f.nan? || seconds.negative?

      # Ten years at most: a larger number is a mistake or an attack, and a Float that large is not a time.
      [seconds.to_f, 315_360_000.0].min
    end

    def initialize(config, http_client:, user_agent:, proxy: nil, token_source: nil)
      super(config)
      @token_source = token_source
      @http_client = http_client
      @proxy = proxy
      @user_agent = user_agent
      @default_headers['User-Agent'] = user_agent
    end

    # The configuration holds the token, so it is left out of anything printed.
    def inspect
      "#<#{self.class.name}>"
    end

    # The generated method with the Idempotency-Key of a write and the errors added. A call is sent once: this class never retries, the
    # caller decides (see {Error#retryable?}, which is advice only).
    def call_api(http_method, path, opts = {})
      headers = (opts[:header_params] || {}).dup
      per_call = RequestOptions.build(opts[:request_options])
      require_ids(path)
      require_sendable_headers(opts[:header_params], per_call)

      write = WRITES.include?(http_method.to_s.upcase)
      broker_write = opts[:broker_write] == true
      # A preview (`dry_run=true`) changes nothing and needs no key, so none can be sent: it is refused like a read's.
      preview = opts[:query_params].is_a?(Hash) && opts[:query_params].any? { |name, value| name.to_s == 'dry_run' && value.to_s == 'true' }
      unless per_call.idempotency_key.to_s.strip.empty? || (write && !preview)
        raise InvalidArgumentError, "idempotency_key: only goes with a write that is applied; a #{preview ? 'preview' : 'read'} has no Idempotency-Key"
      end

      # An empty key is no key (libcurl drops an empty header): it gets a new one, like a key left out.
      headers.delete_if { |name, value| name.to_s.casecmp?('idempotency-key') && value.to_s.strip.empty? }
      given = headers.find { |name, _| name.to_s.casecmp?('idempotency-key') }
      headers[:'Idempotency-Key'] = per_call.idempotency_key.to_s if given.nil? && write && !preview && !per_call.idempotency_key.to_s.strip.empty?
      given = headers.find { |name, _| name.to_s.casecmp?('idempotency-key') }
      headers[:'Idempotency-Key'] = SecureRandom.uuid if write && !preview && given.nil?
      key = (given ? given[1] : headers[:'Idempotency-Key']).to_s if write && !preview
      applies = write && !preview
      # Asked once for this request, before anything is sent: a failure is not an unknown outcome.
      token = @token_source&.token

      opts = opts.merge(header_params: headers)
      opts = opts.merge(body: without_nils(opts[:body])) if broker_write && opts[:body].is_a?(String)
      request = build_request(http_method, path, opts)
      per_call.apply(request)
      limit_connect(request)
      cap = SessionCap.new(request) if path.end_with?('/v1/streaming/sessions')
      request.options[:headers]['Authorization'] = "Bearer #{token}" unless token.nil?
      sent = true
      response = applies ? perform_write(request, key) : perform(request)
      cap&.check(response, applies)
      # An answer cut by the timeout or a broken connection after its status line is no answer, whatever status it began with.
      status = incomplete?(response) ? 0 : response.code.to_i
      secret = SECRET_ANSWERS.any? { |operation| operation.match?(path) }
      notify(per_call, response, status, write, broker_write, applies, secret) if status.positive?

      # Noted only now, for {Unwrapping}: the caller's `http_client:` and `on_response:` ran above and may have made calls of their own.
      Thread.current[LAST_WRITE_KEY] = key
      return decode(response, status, opts[:return_type], applies, secret) if status.between?(200, 299)

      error = error_for(response, status)
      error.retryable, error.outcome_unknown = advise(error, response, write, broker_write, applies: applies)
      raise error
    rescue Error => e
      e.idempotency_key ||= key if key
      raise
    rescue StandardError
      raise
    rescue Exception => e # an Interrupt, a kill signal, the exit of a Timeout: noted and passed on as it is
      mark_unknown(e, key) if sent && applies
      raise
    end

    # The body of a write, with a BigDecimal or an Integer given for a decimal member as the exact decimal string (see {Decimals}).
    def object_to_http_body(model)
      super(Decimals.normalize(model))
    end

    def build_request(http_method, path, opts = {})
      # The generated code escapes a path parameter as a form value: a space is `+`, which the API reads as a plus in a path. A real
      # plus is `%2B` by now.
      request = super(http_method, path.gsub('+', '%20'), opts)
      request.options[:proxy] = @proxy unless @proxy.nil?
      # The API never redirects, and a followed redirect would send an order and its key again, possibly to another host.
      request.options[:followlocation] = false
      # libcurl decodes a gzipped answer only when it is asked for, and reads a list such as `identity, gzip`.
      request.options[:accept_encoding] = 'gzip'
      request
    end

    private

    # Cuts a streaming session answer off past a mebibyte: a real one is small, and libcurl would hold any size in memory.
    class SessionCap
      LIMIT = 1 << 20

      def initialize(request)
        @body = String.new(encoding: Encoding::BINARY)
        request.on_body do |chunk|
          @body << chunk
          :abort if @body.bytesize > LIMIT
        end
        # with a body callback libcurl keeps no body of its own
        request.on_complete { |response| response.options[:response_body] = @body unless @body.empty? }
      end

      # A transport that answers without running the request (a stub) is measured by what it answered.
      def check(response, applies)
        return unless [@body.bytesize, response.body.to_s.bytesize].max > LIMIT

        error = ConnectionError.new("The answer of the API is larger than #{LIMIT} bytes.")
        error.outcome_unknown = applies
        raise error
      end
    end
    private_constant :SessionCap

    # The body of an order without its null members: a member set to nil and one left unset are the same order, so a repeat with its
    # idempotency key sends the same bytes. (In a strategy setting nil does say something, and those calls are not at a broker.)
    def without_nils(body)
      JSON.generate(drop_nils(JSON.parse(body)))
    end

    def drop_nils(value)
      case value
      when Hash then value.each_with_object({}) { |(name, member), kept| kept[name] = drop_nils(member) unless member.nil? }
      when Array then value.map { |member| drop_nils(member) }
      else value
      end
    end

    # An empty id would call another route (`DELETE .../orders/` is not the cancel of one order), and libcurl resolves `.` and `..` away.
    def require_ids(path)
      return unless path.split('/', -1).drop(1).any? { |segment| ['', '.', '..'].include?(segment) }

      raise InvalidArgumentError, 'An id in the path of this call is empty, "." or "..".'
    end

    # A connection gets part of the call's time, so one that never opens fails as such rather than using all of it.
    def limit_connect(request)
      total = request.options[:timeout]
      request.options[:connecttimeout_ms] = (total * 800).to_i.clamp(1, CONNECT_TIMEOUT_MS) unless total.nil?
    end

    # See {HeaderValue}. The message never repeats the value.
    def require_sendable_headers(header_params, per_call)
      headers = (header_params || {}).to_a + (per_call.headers || {}).to_a + [['Idempotency-Key', per_call.idempotency_key]]
      return if headers.all? { |name, value| [name, value].all? { |text| HeaderValue.sendable?(text) } }

      raise InvalidArgumentError, 'A header of this call (the Idempotency-Key or one of headers:) has a line break, a control character or a character outside ASCII.'
    end

    def perform(request)
      @http_client ? @http_client.call(request) : request.run
    end

    # A write whose answer is never read because an error was raised into the call (a cancellation by `Thread#raise`, a
    # `Timeout.timeout` with a StandardError class) may have been applied. Anything that is not a StandardError (`Interrupt`, a signal)
    # goes on as it is, with {#mark_unknown}.
    def perform_write(request, key)
      perform(request)
    rescue Error => e
      # An `http_client:` raised it instead of answering, so what became of the write is not known, whatever the error says on its
      # own: this gem did not raise it, and cannot know that nothing was sent.
      e.retryable = false
      e.outcome_unknown = true
      e.idempotency_key = key
      raise
    rescue StandardError => e
      error = ConnectionError.new("The call was cut off by #{e.class.name || 'an error'} before its answer was read.")
      error.outcome_unknown = true
      # no cause: the message of what was raised can repeat the address or the body of the request, which hold secrets
      raise error, cause: nil
    end

    # Gives an exception that is not this gem's, and must stay what it is, the two readers an {Error} of a cut off write has.
    def mark_unknown(exception, key)
      return if exception.frozen?

      exception.define_singleton_method(:idempotency_key) { key }
      exception.define_singleton_method(:outcome_unknown?) { true }
    end

    # The `on_response:` callback runs after the API answered, so after a write its failure must not lose what that answer means. After a
    # read or a preview, which change nothing, what it raised passes through as it is.
    def notify(per_call, response, status, write, broker_write, applies, secret)
      info = response_info(response, status)
      per_call.notify(info)
    rescue StandardError => e
      unless applies
        Thread.current[CALLBACK_RAISED] = e
        raise
      end

      error = callback_error(e, info, response, write, broker_write, secret)
      # On a call with a secret, what the callback raised may repeat it: the message names its class, and it is not kept as the cause.
      raise error, cause: nil if secret

      raise error
    end

    # On an error status the refusal of the API goes along: its code, problem, body and request id. On a 2xx the body does, unless it
    # holds a secret.
    def callback_error(raised, info, response, write, broker_write, secret)
      succeeded = info.status.between?(200, 299)
      api = error_for(response, info.status) unless succeeded
      message = "The on_response callback raised #{raised.class} after the API answered HTTP #{info.status}."
      message = "#{message} #{BODY_LEFT_OUT}" if succeeded && secret
      body = secret ? nil : response.body if succeeded
      error = CallbackError.new(message, status: info.status, code: api&.code, problem: api&.problem, body: api ? api.body : body,
                                request_id: api&.request_id || info.request_id, retry_after: info.retry_after, headers: info.headers)
      error.retryable = false
      error.outcome_unknown = api.nil? || advise(api, response, write, broker_write, applies: true).last
      error
    end

    def response_info(response, status)
      ResponseInfo.new(status, (response.headers || {}).to_h, header(response, 'X-Request-Id') || request_id(response), parse_retry_after(header(response, 'Retry-After')))
    end

    def decode(response, status, return_type, applies, secret)
      data = return_type ? deserialize(response, return_type) : nil
      # An empty body, `null` or `[]` is not the object the call answers, for a read too.
      raise 'it holds no object' if return_type && data.nil?

      Thread.current[LAST_RESPONSE] = ResponseInfo.new(status, (response.headers || {}).to_h, header(response, 'X-Request-Id'), parse_retry_after(header(response, 'Retry-After')))
      Thread.current[LAST_BODY] = applies ? [(response.body.to_s unless secret), secret, (secret && says_applied?(response))] : nil

      [data, status, response.headers]
    rescue StandardError => e
      raise if e.is_a?(Error)

      message = "The answer could not be read: #{unreadable_reason(e)}"
      message = "#{message.chomp('.')}. #{BODY_LEFT_OUT}" if secret
      error = DecodeError.new(message, status: status, body: (response.body unless secret),
                                                                                        request_id: header(response, 'X-Request-Id'),
                                                                                        retry_after: parse_retry_after(header(response, 'Retry-After')),
                                                                                        headers: (response.headers || {}).to_h)
      error.outcome_unknown = applies
      # the parser's error repeats the body, and a printed cause with it
      raise error, cause: nil
    end

    # The one fact kept of an answer whose body is left out: `result.applied`.
    def says_applied?(response)
      result = body_hash(response)['result']
      result.is_a?(Hash) && result['applied'] == true
    end

    # What a message may say about an answer that could not be read: never the parser's words, which repeat the body. A RuntimeError is
    # the generated client's (or the one above) and names the content type or the empty answer.
    def unreadable_reason(error)
      return error.message[0, 200] if error.instance_of?(RuntimeError)
      return 'it is not JSON' if error.is_a?(JSON::ParserError)

      "it is not what this call answers (#{error.class})"
    end

    # The advice of {Error#retryable?} and {Error#outcome_unknown?}, from one place (nothing here repeats a call): `[retryable, unknown]`,
    # never both true. A read may be repeated after a 429, a 502, 503 or 504 and any failure without an answer. A write only after a
    # 429, after a 503 that carries Retry-After and does not say the outcome is unknown or the key kept, and after a connection that
    # failed before the request was sent. A write answered with its key kept is unknown on any status. `broker_write` (an order, a modification, a close) only after a 429 and a connection failure
    # before the request was sent. The outcome of a write that is applied (not a preview) is unknown when it may have been applied and
    # is not safe to repeat: no answer after the request was sent, a bare 502, 503 or 504, a 408; for an order or position write any 5xx (500 included, a 503 with Retry-After too) and a 408.
    def advise(error, response, write, broker_write, applies:)
      retryable = safe_to_repeat?(error, response, write, broker_write)
      # What the answer to a write says is believed on any status; a preview applies nothing.
      return [false, true] if applies && (body_hash(response)['outcome_unknown'] == true || key_in_progress?(error, response) || key_kept?(response))
      # the body of a 5xx that cannot be unpacked may have said so
      return [false, true] if applies && error.status.to_i >= 500 && unread_encoded_body?(response)

      unknown = applies && !retryable && (error.status.nil? ? !unsent?(response) : unknown_status?(error.status, broker_write))
      [retryable, unknown]
    end

    # A key in progress or kept (409) does not say whether the first call was applied. Every documented 409 has a code, so one
    # without a readable code may have been that one.
    def key_in_progress?(error, response)
      return false unless error.status == 409

      code = body_hash(response)['code']
      !code.is_a?(String) || code == 'idempotency_in_progress'
    end

    # The API keeps a key only when the call may have been applied, on any status.
    def key_kept?(response)
      header(response, 'Idempotency-Key-Kept').to_s.casecmp('true').zero?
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

      body_hash(response)['outcome_unknown'] != true && !key_kept?(response)
    end

    def unpackable?(response)
      response.return_code == :bad_content_encoding
    end

    # A body that names an encoding and could not be read: it could not be unpacked, or libcurl gave nothing, or only the start of a
    # JSON object (which is all it says of a gzip stream that is cut short).
    def unread_encoded_body?(response)
      return true if unpackable?(response)

      encoding = header(response, 'Content-Encoding').to_s.strip
      return false if encoding.empty? || encoding.casecmp?('identity')

      # as bytes: an error page need not be UTF-8, and stripping text that is not raises
      text = response.body.to_s.b.lstrip
      text.empty? || (text.start_with?('{') && body_hash(response).empty?)
    end

    # libcurl gave up before the answer was whole (a timeout, a reset, a stalled body), which a mocked response (no return code) never does.
    def incomplete?(response)
      # an error answer whose body cannot be unpacked still arrived: its status is what the API said
      return false if unpackable?(response) && response.code.to_i >= 300

      !response.return_code.nil? && response.return_code != :ok
    end

    # Proof that not a byte of the request left: the host could not be resolved or reached, the TLS handshake failed or the time ran
    # out, and `pretransfer_time` says no request began. Anything missing or contradicting that leaves a write's outcome unknown.
    # `pretransfer_time` is the number to go by: it is 0 until a request is about to be written, and libcurl keeps it when it sends the
    # request again over a new connection because a reused one died, so a refused second try is not "not sent". `request_size` and
    # `size_upload` only ever speak against: the libcurl of macOS says `request_size` 0 for requests it did send.
    def unsent?(response)
      # A caller's `http_client:` may have tried more than once, and its answer tells of the last attempt only.
      return false if @http_client

      sent = response.options
      return false unless sent[:pretransfer_time]&.zero? && !sent[:request_size]&.positive? && !sent[:size_upload]&.positive?

      response.code.to_i.zero? && NEVER_SENT.include?(response.return_code)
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
                  # a write that was answered and then cut off did reach the API
                  what = unsent?(response) ? 'The API could not be reached' : 'No whole answer arrived from the API'
                  ConnectionError.new(reason.nil? ? "#{what}." : "#{what}: #{reason}")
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
      self.class.error_class(status)
    end

    # The class of the error of a status, which a refused handshake of a stream raises too. @api private
    def self.error_class(status)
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

      Problem.build_from_hash(body)
    # whatever the generated readers raise on a member of another type, the refusal itself must still be raised
    rescue StandardError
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
      Transport.retry_after_seconds(value)
    end
  end
end
