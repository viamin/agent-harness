# frozen_string_literal: true

require "securerandom"
require "time"
require "ruby_llm"
require_relative "attempt_report"
require_relative "provider_error_detail"
require_relative "ruby_llm_chat_adapter"
require_relative "schema_response"

module AgentHarness
  module Api
    # Executes one normalized chat response without running application tools.
    class ChatTransport
      RESERVED_HEADERS = {
        anthropic: %w[x-api-key anthropic-version],
        openai: %w[authorization]
      }.freeze
      PROTOCOLS = {
        anthropic: %i[messages],
        openai: %i[responses chat_completions]
      }.freeze
      DEFAULT_RETRY = {max_attempts: 1, base_delay_seconds: 0, max_delay_seconds: 0}.freeze

      # Raised when the caller's observer fails. Observer bugs stay outside
      # provider error classification, abort the in-flight request, and are
      # never re-invoked with a synthetic terminal event.
      class ObserverError < StandardError
      end

      def initialize(adapter: RubyLlmChatAdapter.new, id_generator: -> { SecureRandom.uuid }, sleeper: Kernel.method(:sleep))
        @adapter = adapter
        @id_generator = id_generator
        @sleeper = sleeper
      end

      def call(request, observer: nil, &on_event)
        execution = Execution.new(request, adapter: @adapter, id_generator: @id_generator,
          sleeper: @sleeper, observer: observer || on_event)
        execution.call
      end

      # Holds mutable state for exactly one request, keeping the transport reusable.
      class Execution
        def initialize(request, adapter:, id_generator:, sleeper:, observer:)
          @request = symbolize(request)
          @adapter = adapter
          @id_generator = id_generator
          @sleeper = sleeper
          @observer = observer
          @attempts = []
          @sequence = 0
          @partial_content = +""
          @stream_tool_calls = {}
          @tool_ids = {}
          validate!
        end

        def call
          return unsupported_schema_result unless schema_mode_supported?
          return cancelled_result unless active?

          candidates.each_with_index do |candidate, candidate_index|
            result = attempt_candidate(candidate, candidate_index)
            return result if terminal?(result)
          end
          failed_result(@last_error, @last_candidate)
        end

        private

        attr_reader :request, :attempts

        def attempt_candidate(candidate, candidate_index)
          loop do
            return cancelled_result(candidate) unless active?
            return failed_result(@last_error, candidate) if attempts.length >= retry_config[:max_attempts]

            result = perform_attempt(candidate)
            return result if result[:status] == :succeeded || result[:status] == :partial
            return cancelled_result(candidate) unless active?

            @last_error = result[:error]
            @last_candidate = candidate
            return result if select_fallback(result, candidate_index)
            return result unless retryable?(result)

            backoff
          end
        end

        def perform_attempt(candidate)
          accounting = nil
          streamed_usage = nil
          provider_usage = -> { !streamed_usage.nil? }
          prepared_chat = @adapter.prepare(
            candidate: candidate,
            messages: request[:messages],
            tools: request[:tools] || [],
            max_output_tokens: request[:max_output_tokens],
            temperature: request[:temperature],
            timeout: request[:timeout],
            schema: schema_payload,
            on_accounting: ->(facts) { accounting = facts },
            provider_usage: provider_usage
          )
          attempt_id = @id_generator.call
          started_at = Time.now.utc
          emitted = false
          emit(:response_started, attempt_id:, candidate: candidate_identity(candidate))

          adapter_result = @adapter.call(
            candidate: candidate,
            messages: request[:messages],
            tools: request[:tools] || [],
            max_output_tokens: request[:max_output_tokens],
            temperature: request[:temperature],
            stream: request[:stream] == true,
            timeout: request[:timeout],
            cancellation: request[:cancellation],
            schema: schema_payload,
            on_accounting: ->(facts) { accounting = facts },
            prepared_chat: prepared_chat
          ) do |event|
            event = normalize_stream_event(event)
            emitted = true if output_event?(event)
            streamed_usage = event.except(:type) if event[:type] == :usage_updated
            accumulate(event)
            emit(event.fetch(:type), attempt_id:, **event.except(:type))
          end
          raise RubyLLM::CancelledError unless active?

          success(candidate, attempt_id, started_at, adapter_result, accounting)
        rescue ObserverError
          raise
        rescue => error
          return failed_result(classify(error), candidate) unless attempt_id

          failure(candidate, attempt_id, started_at, classify(error), partial: emitted,
            accounting: accounting || {
              usage: streamed_usage, provider_reported: !streamed_usage.nil?
            })
        end

        def success(candidate, attempt_id, started_at, adapter_result, accounting)
          accounting ||= {usage: adapter_result[:usage], provider_reported: !adapter_result[:usage].nil?}
          schema_result = normalize_schema_response(adapter_result)
          outcome = terminal_outcome(adapter_result, schema_result)
          append_attempt(candidate, attempt_id, started_at, outcome[:status], error: outcome[:error],
            finish_reason: adapter_result[:finish_reason], refusal: adapter_result[:refusal], **accounting)
          result = base_result(candidate).merge(
            status: outcome[:status],
            content: schema_result[:content],
            parsed: schema_result[:parsed],
            tool_calls: normalize_tool_calls(adapter_result[:tool_calls]),
            provider_state: adapter_result[:provider_state],
            finish_reason: adapter_result[:finish_reason],
            refusal: adapter_result[:refusal] == true,
            usage: aggregate_usage,
            error: outcome[:error]
          )
          event = (outcome[:status] == :succeeded) ? :response_completed : :response_failed
          emit(event, attempt_id:, result: result)
          result
        end

        def terminal_outcome(adapter_result, schema_result)
          return {status: schema_result[:error] ? :failed : :succeeded, error: schema_result[:error]} if schema_operation?
          return chat_failure(adapter_result, :refusal, partial: false) if adapter_result[:refusal]
          if adapter_result[:finish_reason]&.to_sym == :max_tokens
            return chat_failure(adapter_result, :truncated_output, partial: adapter_result[:content].to_s.strip != "")
          end
          return {status: :succeeded, error: nil} if Array(adapter_result[:tool_calls]).any?
          return {status: :succeeded, error: nil} unless adapter_result[:content].to_s.strip.empty?

          chat_failure(adapter_result, :empty_response, partial: false, retryable: true)
        end

        def chat_failure(adapter_result, code, partial:, retryable: false)
          error = {
            category: :invalid_response,
            code: code,
            retryable: retryable,
            message: "Chat response failed (invalid_response/#{code})",
            finish_reason: adapter_result[:finish_reason],
            refusal: adapter_result[:refusal] == true
          }.compact
          {status: partial ? :partial : :failed, error: error}
        end

        def normalize_schema_response(adapter_result)
          return {content: adapter_result[:content] || "", parsed: nil, error: nil} unless schema_operation?

          SchemaResponse.new(schema_definition).call(adapter_result)
        end

        def failure(candidate, attempt_id, started_at, error, partial:, accounting:)
          status = failure_status(error, partial)
          error = error.merge(retryable: false) if partial
          append_attempt(candidate, attempt_id, started_at, status, error: error, **accounting)
          result = base_result(candidate).merge(
            status: status,
            content: partial ? @partial_content.dup : "",
            tool_calls: partial_tool_calls,
            finish_reason: nil,
            refusal: false,
            usage: aggregate_usage,
            error: error
          )
          emit((status == :cancelled) ? :response_cancelled : :response_failed, attempt_id:, result: result)
          result
        end

        def fallback_allowed?(result, candidate_index)
          return false if result[:status] == :partial
          return false unless fallback_categories.include?(result.dig(:error, :category))
          return false unless candidates[candidate_index + 1]

          true
        end

        def select_fallback(result, candidate_index)
          return false unless fallback_allowed?(result, candidate_index)

          next_candidate = candidates[candidate_index + 1]
          emit(:fallback_selected, attempt_id: attempts.last[:attempt_id],
            from: candidate_identity(candidates[candidate_index]),
            to: candidate_identity(next_candidate), error: result[:error])
          true
        end

        def retryable?(result)
          result.dig(:error, :retryable) && attempts.length < retry_config[:max_attempts]
        end

        def terminal?(result)
          return true if %i[succeeded partial cancelled].include?(result[:status])
          return true unless fallback_categories.include?(result.dig(:error, :category))

          attempts.length >= retry_config[:max_attempts]
        end

        def backoff
          exponent = [attempts.length - 1, 0].max
          delay = retry_config[:base_delay_seconds] * (2**exponent)
          delay = [delay, @last_error[:retry_after_seconds].to_f].max
          cap = retry_config[:max_delay_seconds]
          remaining = cap.nil? ? delay : [delay, cap].min
          while remaining.positive? && active?
            interval = [remaining, 0.05].min
            @sleeper.call(interval)
            remaining -= interval
          end
        end

        def emit(type, attempt_id:, **payload)
          @sequence += 1
          event = payload.merge(type: type, request_id: request[:request_id], attempt_id: attempt_id, sequence: @sequence)
          deliver(event) if @observer
        end

        # Observer exceptions are caller bugs, not provider failures: they
        # abort the in-flight request and surface directly instead of being
        # classified or retried as provider errors.
        def deliver(event)
          @observer.respond_to?(:on_chat_event) ? @observer.on_chat_event(event) : @observer.call(event)
        rescue => error
          raise ObserverError, "chat observer failed: #{error.class} #{error.message}", error.backtrace
        end

        def accumulate(event)
          @partial_content << event[:content].to_s if event[:type] == :text_delta
          return unless event[:id]

          call = (@stream_tool_calls[event[:id]] ||= {
            id: event[:id], provider_id: event[:provider_id], name: event[:name],
            arguments_json: +"", status: :incomplete
          })
          call[:arguments_json] << event[:arguments_json].to_s if event[:type] == :tool_call_delta
          if event[:type] == :tool_call_completed
            call[:arguments_json] = event[:arguments_json]
            call[:status] = :completed
          end
        end

        def output_event?(event)
          %i[text_delta tool_call_started tool_call_delta tool_call_completed].include?(event[:type])
        end

        def partial_tool_calls
          @stream_tool_calls.values.map(&:dup)
        end

        def normalize_tool_calls(tool_calls)
          Array(tool_calls).map do |call|
            id = call[:provider_id].nil? ? @id_generator.call : tool_id(call[:provider_id])
            call.merge(id: id, status: :completed)
          end
        end

        def normalize_stream_event(event)
          return event unless event[:provider_id]

          event.merge(id: tool_id(event[:provider_id]))
        end

        def tool_id(provider_id)
          @tool_ids[provider_id] ||= @id_generator.call
        end

        def base_result(candidate)
          {
            request_id: request[:request_id],
            provider: candidate&.dig(:provider),
            model: candidate&.dig(:model),
            protocol: candidate&.dig(:protocol),
            authentication_mode: candidate&.dig(:authentication_mode),
            parsed: nil,
            attempts: attempts.dup,
            provider_request_id: nil
          }
        end

        def failed_result(error, candidate)
          base_result(candidate).merge(status: :failed, content: "", tool_calls: [], finish_reason: nil,
            refusal: false, usage: aggregate_usage, error: error)
        end

        def cancelled_result(candidate = candidates.first)
          error = {category: :cancelled, code: :cancelled, retryable: false, message: "Request cancelled"}
          base_result(candidate).merge(status: :cancelled, content: "", tool_calls: [], finish_reason: nil,
            refusal: false, usage: aggregate_usage, error: error)
        end

        def append_attempt(candidate, attempt_id, started_at, status, error: nil, usage: nil, cost: nil,
          provider_reported: false, finish_reason: nil, refusal: false)
          cost = cost.merge(priced_at: Time.now.utc) if cost
          report = AttemptReport.new(
            attempt_id: attempt_id,
            request_id: request[:request_id],
            number: attempts.length + 1,
            provider: candidate[:provider],
            model: candidate[:model],
            status: status,
            started_at: started_at.iso8601(6),
            finished_at: Time.now.utc.iso8601(6),
            usage: usage,
            cost: cost,
            provider_reported: provider_reported,
            finish_reason: finish_reason,
            refusal: refusal,
            error: error
          ).attributes
          attempts << report
          emit(:attempt_completed, attempt_id:, attempt: report)
        end

        def aggregate_usage
          reports = attempts.filter_map { |attempt| attempt[:usage] }
          return if reports.empty?

          %i[input_tokens output_tokens cache_read_tokens cache_write_tokens thinking_tokens total_tokens].to_h do |key|
            values = reports.filter_map { |usage| usage[key] }
            [key, values.empty? ? nil : values.sum]
          end.compact
        end

        def classify(error)
          ErrorClassifier.call(error)
        end

        def failure_status(error, partial)
          return :cancelled if error[:category] == :cancelled
          return :partial if partial

          :failed
        end

        def candidates = request[:candidates]
        def retry_config = @retry_config ||= DEFAULT_RETRY.merge(request[:retry] || {})
        def fallback_categories = Array(request.dig(:fallback, :on_error_categories)).map(&:to_sym)

        def active?
          token = request[:cancellation]
          return true unless token

          cancelled = token.respond_to?(:cancelled?) ? token.cancelled? : token.call
          !cancelled
        end

        def validate!
          unless %i[chat schema].include?(request[:operation]&.to_sym)
            raise ArgumentError, "operation must be :chat or :schema"
          end
          raise ArgumentError, "request_id is required" if request[:request_id].to_s.empty?
          raise ArgumentError, "candidates must not be empty" if !request[:candidates].is_a?(Array) || request[:candidates].empty?
          raise ArgumentError, "messages must be an array" unless request[:messages].is_a?(Array)
          raise ArgumentError, "schema is required for a schema operation" if schema_operation? && !request[:schema].is_a?(Hash)
          validate_attempt_limit!
          candidates.each { |candidate| validate_candidate!(candidate) }
        end

        def schema_operation?
          request[:operation].to_sym == :schema
        end

        def schema_mode_supported?
          return true unless schema_operation?

          request[:stream] != true && (!request[:schema_mode] || request[:schema_mode].to_sym == :json_schema)
        end

        def schema_payload
          return unless schema_operation?

          raw = request[:schema]
          return raw.merge(name: request[:schema_name] || raw[:name]) if raw[:schema]

          {name: request[:schema_name] || raw[:title] || "response", schema: raw}
        end

        def schema_definition
          schema_payload.fetch(:schema)
        end

        def unsupported_schema_result
          error = {
            category: :unsupported,
            code: :structured_output_not_supported,
            retryable: false,
            message: "Schema request failed (unsupported/structured_output_not_supported)"
          }
          failed_result(error, candidates.first)
        end

        def validate_attempt_limit!
          limit = retry_config[:max_attempts]
          raise ArgumentError, "retry.max_attempts must be a positive integer" unless limit.is_a?(Integer) && limit.positive?
        end

        def validate_candidate!(candidate)
          candidate.replace(symbolize(candidate))
          %i[provider model protocol authentication_mode credentials].each do |key|
            raise ArgumentError, "candidate.#{key} is required" if candidate[key].nil?
          end
          raise ArgumentError, "only api_key authentication is supported" unless candidate[:authentication_mode].to_sym == :api_key
          supported_protocols = PROTOCOLS[candidate[:provider].to_sym]
          unless supported_protocols&.include?(candidate[:protocol].to_sym)
            raise ArgumentError, "unsupported provider/protocol combination"
          end

          headers = candidate[:headers] || {}
          reserved_names = RESERVED_HEADERS.fetch(candidate[:provider].to_sym, RESERVED_HEADERS.values.flatten)
          reserved = headers.keys.map { |key| key.to_s.downcase } & reserved_names
          raise ArgumentError, "reserved header override: #{reserved.first}" if reserved.any?
        end

        def candidate_identity(candidate)
          candidate.slice(:provider, :model, :protocol, :authentication_mode)
        end

        def symbolize(value)
          if value.is_a?(Hash)
            return value.each_with_object({}) do |(key, child), normalized|
              symbol = key.to_sym
              normalized[symbol] = (symbol == :headers) ? child.dup : symbolize(child)
            end
          end
          return value.map { |child| symbolize(child) } if value.is_a?(Array)

          value
        end
      end
    end

    module ErrorClassifier
      ACTIONABLE_DETAIL_ERRORS = [
        RubyLLM::BadRequestError,
        RubyLlmChatAdapter::UnsupportedOptionError
      ].freeze

      TRANSIENT = {
        Faraday::TimeoutError => :timeout,
        Faraday::ConnectionFailed => :connection_failed,
        Faraday::SSLError => :connection_failed,
        RubyLLM::RateLimitError => :rate_limited,
        RubyLLM::ServerError => :server_error,
        RubyLLM::ServiceUnavailableError => :service_unavailable,
        RubyLLM::OverloadedError => :overloaded
      }.freeze

      NON_RETRYABLE = {
        RubyLlmChatAdapter::MissingCredentialError => [:authentication, :invalid_credential],
        RubyLLM::UnauthorizedError => [:authentication, :invalid_credential],
        RubyLLM::ForbiddenError => [:authorization, :permission_denied],
        RubyLLM::PaymentRequiredError => [:billing, :billing_unavailable],
        RubyLLM::ContextLengthExceededError => [:context_length, :context_length_exceeded],
        RubyLLM::BadRequestError => [:invalid_request, :invalid_request],
        RubyLlmChatAdapter::UnsupportedOptionError => [:unsupported, :unsupported_capability],
        RubyLLM::UnsupportedServerToolError => [:unsupported, :unsupported_capability],
        RubyLLM::ToolCallParseError => [:invalid_response, :invalid_tool_arguments],
        JSON::ParserError => [:invalid_response, :invalid_tool_arguments],
        RubyLLM::ModelNotFoundError => [:configuration, :invalid_configuration],
        RubyLLM::ConfigurationError => [:configuration, :invalid_configuration],
        RubyLLM::CancelledError => [:cancelled, :cancelled]
      }.freeze

      def self.call(error)
        transient = TRANSIENT.find { |klass, _| error.is_a?(klass) }
        return payload(error, :transient, transient.last, true) if transient

        permanent = NON_RETRYABLE.find { |klass, _| error.is_a?(klass) }
        return payload(error, *permanent.last, false) if permanent

        payload(error, :unknown, :unclassified_provider_error, false)
      end

      def self.payload(error, category, code, retryable)
        payload = {category: category, code: code, retryable: retryable, message: safe_message(error, category, code)}
        http_status = http_status(error)
        payload[:http_status] = http_status if http_status
        retry_after = retry_after_seconds(error)
        payload[:retry_after_seconds] = retry_after if retry_after
        payload
      end
      private_class_method :payload

      def self.http_status(error)
        return unless error.respond_to?(:response) && error.response

        value = error.response.respond_to?(:status) ? error.response.status : error.response[:status]
        status = Integer(value, exception: false)
        status if status&.between?(100, 599)
      end
      private_class_method :http_status

      def self.retry_after_seconds(error)
        return unless error.respond_to?(:response) && error.response

        headers = error.response.respond_to?(:headers) ? error.response.headers : error.response[:response_headers]
        value = headers&.find { |key, _| key.to_s.casecmp?("retry-after") }&.last
        delay = Float(value, exception: false)
        return delay if delay&.finite? && delay >= 0

        delay = Time.httpdate(value.to_s) - Time.now
        [delay, 0].max
      rescue ArgumentError, TypeError
        nil
      end
      private_class_method :retry_after_seconds

      def self.safe_message(error, category, code)
        summary = "Chat request failed (#{category}/#{code})"
        return summary unless ACTIONABLE_DETAIL_ERRORS.any? { |klass| error.is_a?(klass) }

        detail = ProviderErrorDetail.call(error)
        detail.to_s.empty? ? summary : "#{summary}: #{detail}"
      end
      private_class_method :safe_message
    end
  end
end
