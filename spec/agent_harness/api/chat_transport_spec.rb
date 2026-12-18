# frozen_string_literal: true

require "spec_helper"

RSpec.describe AgentHarness::Api::ChatTransport do
  subject(:transport) do
    described_class.new(adapter: adapter, id_generator: id_generator, sleeper: ->(_seconds) {})
  end

  let(:adapter) { instance_double(AgentHarness::Api::RubyLlmChatAdapter) }
  let(:generated_ids) { %w[attempt-1 tool-1 tool-2 attempt-2] }
  let(:id_generator) { -> { generated_ids.shift } }
  let(:candidate) do
    {
      provider: :anthropic,
      model: "claude-test",
      protocol: :messages,
      authentication_mode: :api_key,
      credentials: {api_key: "secret-a"}
    }
  end
  let(:request) do
    {
      request_id: "request-1",
      operation: :chat,
      candidates: [candidate],
      messages: [
        {id: "system-1", role: :system, content: [{type: :text, text: "Be concise"}]},
        {id: "user-1", role: :user, content: [{type: :text, text: "Hello"}]}
      ],
      tools: [],
      retry: {max_attempts: 1}
    }
  end

  before do
    allow(adapter).to receive(:prepare).and_return(:prepared_chat)
    allow(adapter).to receive(:call)
  end

  it "returns normalized content, usage, and multiple tool calls" do
    allow(adapter).to receive(:call).and_return(
      content: "",
      model: "claude-test",
      finish_reason: :tool_calls,
      usage: {input_tokens: 12, output_tokens: 4, total_tokens: 16},
      provider_state: {protocol: :responses, output: [{"type" => "reasoning"}]},
      tool_calls: [
        {provider_id: "call-a", name: "first", arguments_json: '{"x":1}'},
        {provider_id: "call-b", name: "second", arguments_json: '{"y":2}'}
      ]
    )

    result = transport.call(request)

    expect(result).to include(status: :succeeded, content: "", finish_reason: :tool_calls)
    expect(result[:tool_calls]).to eq([
      {id: "tool-1", provider_id: "call-a", name: "first", arguments_json: '{"x":1}', status: :completed},
      {id: "tool-2", provider_id: "call-b", name: "second", arguments_json: '{"y":2}', status: :completed}
    ])
    expect(result[:usage]).to eq(input_tokens: 12, output_tokens: 4, total_tokens: 16)
    expect(result[:provider_state]).to eq(protocol: :responses, output: [{"type" => "reasoning"}])
    expect(result[:attempts]).to contain_exactly(hash_including(
      usage: {input_tokens: 12, output_tokens: 4, total_tokens: 16},
      cost: nil, provider_reported: true
    ))
  end

  it "classifies an empty completed chat while retaining provider diagnostics and accounting" do
    usage = {input_tokens: 3, output_tokens: 108, total_tokens: 111}
    cost = {input: 0.001, output: 0.002, total: 0.003, currency: "USD", source: :provider_reported}
    allow(adapter).to receive(:call) do |on_accounting:, **|
      on_accounting.call(usage: usage, cost: cost, provider_reported: true)
      {content: " \n\t", model: "claude-test", finish_reason: :stop, usage: usage, tool_calls: []}
    end

    result = transport.call(request)

    expect(result).to include(
      status: :failed, content: " \n\t", finish_reason: :stop, refusal: false,
      usage: usage,
      error: hash_including(category: :invalid_response, code: :empty_response, retryable: true,
        finish_reason: :stop, refusal: false)
    )
    expect(result[:attempts]).to contain_exactly(hash_including(
      status: :failed, usage: usage, provider_reported: true, finish_reason: :stop, refusal: false,
      cost: hash_including(total: 0.003, source: :provider_reported), error: result[:error]
    ))
  end

  it "retains an HTTP status as a safe provider diagnostic" do
    response = Faraday::Response.new(status: 503)
    allow(adapter).to receive(:call).and_raise(RubyLLM::ServiceUnavailableError.new("secret body", response: response))

    result = transport.call(request)

    expect(result[:error]).to include(category: :transient, code: :service_unavailable,
      retryable: true, http_status: 503)
    expect(result[:error].to_s).not_to include("secret body")
  end

  it "classifies reasoning-only output without discarding safe continuation state" do
    provider_state = {protocol: :responses, output: [{"type" => "reasoning", "id" => "reasoning-1"}]}
    allow(adapter).to receive(:call).and_return(
      content: "", model: "gpt-test", finish_reason: :stop, usage: nil,
      tool_calls: [], provider_state: provider_state
    )

    result = transport.call(request)

    expect(result).to include(status: :failed, provider_state: provider_state, finish_reason: :stop)
    expect(result[:error]).to include(category: :invalid_response, code: :empty_response, retryable: true)
  end

  it "reports a refusal as an explicit non-retryable outcome" do
    allow(adapter).to receive(:call).and_return(
      content: "I cannot help with that", model: "claude-test", finish_reason: :content_filter,
      refusal: true, usage: nil, tool_calls: []
    )

    result = transport.call(request.merge(retry: {max_attempts: 3}))

    expect(adapter).to have_received(:call).once
    expect(result).to include(status: :failed, content: "I cannot help with that",
      finish_reason: :content_filter, refusal: true)
    expect(result[:error]).to include(category: :invalid_response, code: :refusal, retryable: false,
      finish_reason: :content_filter, refusal: true)
    expect(result[:attempts]).to contain_exactly(hash_including(
      status: :failed, finish_reason: :content_filter, refusal: true, error: result[:error]
    ))
  end

  it "retains visible truncated output as partial instead of a completed answer" do
    allow(adapter).to receive(:call).and_return(
      content: "A useful but unfinished answer", model: "claude-test", finish_reason: :max_tokens,
      usage: {input_tokens: 4, output_tokens: 10}, tool_calls: []
    )

    result = transport.call(request)

    expect(result).to include(status: :partial, content: "A useful but unfinished answer",
      finish_reason: :max_tokens, refusal: false)
    expect(result[:error]).to include(category: :invalid_response, code: :truncated_output,
      retryable: false, finish_reason: :max_tokens)
    expect(result[:attempts]).to contain_exactly(hash_including(
      status: :partial, finish_reason: :max_tokens, error: result[:error]
    ))
  end

  it "fails an empty truncated response without fabricating usable output" do
    allow(adapter).to receive(:call).and_return(
      content: "", model: "claude-test", finish_reason: :max_tokens,
      usage: nil, tool_calls: []
    )

    result = transport.call(request)

    expect(result).to include(status: :failed, content: "", finish_reason: :max_tokens)
    expect(result[:error]).to include(category: :invalid_response, code: :truncated_output, retryable: false)
  end

  it "retries an unusable empty response only within the caller attempt limit" do
    allow(adapter).to receive(:call).and_return(
      content: "", model: "claude-test", finish_reason: :stop, usage: nil, tool_calls: []
    )

    result = transport.call(request.merge(retry: {max_attempts: 2}))

    expect(adapter).to have_received(:call).twice
    expect(result[:status]).to eq(:failed)
    expect(result[:attempts].map { |attempt| attempt[:status] }).to eq(%i[failed failed])
  end

  it "emits ordered text and exactly one explicit completion event" do
    events = []
    allow(adapter).to receive(:call) do |**args, &stream|
      stream.call(type: :text_delta, content: "hel")
      stream.call(type: :text_delta, content: "lo")
      {content: "hello", model: "claude-test", finish_reason: :stop, usage: nil, tool_calls: []}
    end

    result = transport.call(request.merge(stream: true), observer: ->(event) { events << event })

    expect(events.map { |event| event[:type] }).to eq(
      %i[response_started text_delta text_delta attempt_completed response_completed]
    )
    expect(events.map { |event| event[:sequence] }).to eq([1, 2, 3, 4, 5])
    expect(events.last[:result]).to eq(result)
  end

  it "does not retry or fall back after exposing partial output" do
    events = []
    second = candidate.merge(provider: :openai, model: "gpt-test", protocol: :chat_completions,
      credentials: {api_key: "secret-b"})
    allow(adapter).to receive(:call) do |**_args, &stream|
      stream.call(type: :text_delta, content: "abandoned")
      raise RubyLLM::ServiceUnavailableError, "unavailable"
    end

    result = transport.call(
      request.merge(candidates: [candidate, second], stream: true, retry: {max_attempts: 3},
        fallback: {on_error_categories: [:transient]}),
      observer: ->(event) { events << event }
    )

    expect(adapter).to have_received(:call).once
    expect(result).to include(status: :partial, content: "abandoned")
    expect(result[:error]).to include(category: :transient, retryable: false)
    expect(result[:attempts]).to contain_exactly(hash_including(
      status: :partial, error: hash_including(category: :transient, retryable: false)
    ))
    expect(events.last[:type]).to eq(:response_failed)
  end

  it "preserves completed and incomplete tool calls when a stream is interrupted" do
    allow(adapter).to receive(:call) do |**_args, &stream|
      stream.call(type: :tool_call_started, provider_id: "call-a", name: "lookup")
      stream.call(type: :tool_call_completed, provider_id: "call-a", name: "lookup", arguments_json: '{"id":1}')
      stream.call(type: :tool_call_started, provider_id: "call-b", name: "update")
      stream.call(type: :tool_call_delta, provider_id: "call-b", name: "update", arguments_json: '{"id"')
      raise RubyLLM::ServiceUnavailableError, "stream interrupted"
    end

    result = transport.call(request.merge(stream: true, retry: {max_attempts: 3}))

    expect(adapter).to have_received(:call).once
    expect(result).to include(status: :partial, content: "", finish_reason: nil)
    expect(result[:tool_calls]).to eq([
      {id: "tool-1", provider_id: "call-a", name: "lookup", arguments_json: '{"id":1}', status: :completed},
      {id: "tool-2", provider_id: "call-b", name: "update", arguments_json: '{"id"', status: :incomplete}
    ])
    expect(result[:error]).to include(category: :transient, retryable: false)
  end

  it "assigns distinct harness IDs to tool calls without provider IDs" do
    allow(adapter).to receive(:call).and_return(
      content: "", finish_reason: :tool_calls, usage: nil,
      tool_calls: [
        {provider_id: nil, name: "first", arguments_json: "{}"},
        {provider_id: nil, name: "second", arguments_json: "{}"}
      ]
    )

    result = transport.call(request)

    expect(result[:tool_calls].map { |call| call[:id] }).to eq(%w[tool-1 tool-2])
  end

  it "preserves streamed usage when the provider fails" do
    events = []
    usage = {input_tokens: 12, output_tokens: 3, total_tokens: 15}
    allow(adapter).to receive(:call) do |**_args, &stream|
      stream.call(type: :usage_updated, input_tokens: 12, output_tokens: nil, total_tokens: nil)
      stream.call(type: :usage_updated, **usage)
      raise RubyLLM::ServiceUnavailableError, "unavailable"
    end

    result = transport.call(request.merge(stream: true), observer: ->(event) { events << event })

    expect(result).to include(status: :failed, usage: usage)
    expect(result[:attempts]).to contain_exactly(hash_including(status: :failed, usage: usage))
    expect(events.last).to include(type: :response_failed, result: hash_including(usage: usage))
  end

  it "preserves streamed usage when the provider cancels" do
    events = []
    usage = {input_tokens: 12, output_tokens: 1, total_tokens: 13}
    allow(adapter).to receive(:call) do |**_args, &stream|
      stream.call(type: :usage_updated, **usage)
      raise RubyLLM::CancelledError
    end

    result = transport.call(request.merge(stream: true), observer: ->(event) { events << event })

    expect(result).to include(status: :cancelled, usage: usage)
    expect(result[:attempts]).to contain_exactly(hash_including(status: :cancelled, usage: usage))
    expect(events.last).to include(type: :response_cancelled, result: hash_including(usage: usage))
  end

  it "falls back with isolated candidate credentials before retrying" do
    second = candidate.merge(provider: :openai, model: "gpt-test", protocol: :chat_completions,
      endpoint: "https://compatible.example/v1", headers: {"X-Route" => "tenant-b"},
      credentials: {api_key: "secret-b"})
    calls = 0
    allow(adapter).to receive(:call) do
      calls += 1
      raise RubyLLM::ServiceUnavailableError, "unavailable" if calls == 1

      {content: "ok", model: "gpt-test", finish_reason: :stop, usage: nil, tool_calls: []}
    end

    result = transport.call(request.merge(candidates: [candidate, second], retry: {max_attempts: 3},
      fallback: {on_error_categories: [:transient]}))

    expect(result).to include(status: :succeeded, provider: :openai, model: "gpt-test")
    expect(result[:attempts].map { |attempt| attempt.values_at(:provider, :model) }).to eq([
      [:anthropic, "claude-test"], [:openai, "gpt-test"]
    ])
    expect(adapter).to have_received(:call).with(hash_including(candidate: candidate)).ordered
    expect(adapter).to have_received(:call).with(hash_including(candidate: second)).ordered
  end

  it "notifies the observer before advancing to a fallback candidate" do
    events = []
    second = candidate.merge(provider: :openai, model: "gpt-test", protocol: :chat_completions,
      credentials: {api_key: "secret-b"})
    allow(adapter).to receive(:call).and_raise(RubyLLM::ServiceUnavailableError, "unavailable")

    transport.call(request.merge(candidates: [candidate, second], retry: {max_attempts: 2},
      fallback: {on_error_categories: [:transient]}), observer: ->(event) { events << event })

    fallback = events.find { |event| event[:type] == :fallback_selected }
    expect(fallback).to include(from: hash_including(provider: :anthropic),
      to: hash_including(provider: :openai), error: hash_including(category: :transient))
    expect(events.map { |event| event[:type] }).to eq(
      %i[response_started attempt_completed response_failed fallback_selected
        response_started attempt_completed response_failed]
    )
  end

  it "stops before fallback when its observer notification fails" do
    second = candidate.merge(provider: :openai, model: "gpt-test", protocol: :chat_completions,
      credentials: {api_key: "secret-b"})
    observer = lambda do |event|
      raise "fallback vetoed" if event[:type] == :fallback_selected
    end
    allow(adapter).to receive(:call).and_raise(RubyLLM::ServiceUnavailableError, "unavailable")

    expect do
      transport.call(request.merge(candidates: [candidate, second], retry: {max_attempts: 2},
        fallback: {on_error_categories: [:transient]}), observer: observer)
    end.to raise_error(described_class::ObserverError, /fallback vetoed/)

    expect(adapter).to have_received(:call).once
  end

  it "rechecks cancellation after notifying the observer about fallback" do
    cancelled = false
    second = candidate.merge(provider: :openai, model: "gpt-test", protocol: :chat_completions,
      credentials: {api_key: "secret-b"})
    observer = lambda do |event|
      cancelled = true if event[:type] == :fallback_selected
    end
    allow(adapter).to receive(:call).and_raise(RubyLLM::ServiceUnavailableError, "unavailable")

    result = transport.call(request.merge(candidates: [candidate, second], retry: {max_attempts: 2},
      fallback: {on_error_categories: [:transient]}, cancellation: -> { cancelled }), observer: observer)

    expect(result[:status]).to eq(:cancelled)
    expect(adapter).to have_received(:call).once
  end

  it "classifies unsupported media and malformed tool arguments explicitly" do
    events = []
    errors = [
      AgentHarness::Api::RubyLlmChatAdapter::UnsupportedOptionError.new("unsupported media"),
      JSON::ParserError.new("malformed arguments")
    ]
    allow(adapter).to receive(:prepare) { raise errors.shift }

    unsupported = transport.call(request, observer: ->(event) { events << event })
    invalid_response = transport.call(request, observer: ->(event) { events << event })

    expect(unsupported[:error]).to include(category: :unsupported, code: :unsupported_capability)
    expect(invalid_response[:error]).to include(category: :invalid_response, code: :invalid_tool_arguments)
    expect(unsupported[:attempts]).to be_empty
    expect(invalid_response[:attempts]).to be_empty
    expect(adapter).not_to have_received(:call)
    expect(events).to be_empty
  end

  it "surfaces a failing observer directly without classifying it as a provider error" do
    received = []
    invocations = 0
    observer = ->(event) do
      invocations += 1
      raise "observer bug" if event[:type] == :text_delta

      received << event
    end
    allow(adapter).to receive(:call) do |**_args, &stream|
      stream.call(type: :text_delta, content: "hel")
      raise "the observer failure should have aborted the in-flight chat"
    end

    expect { transport.call(request.merge(stream: true), observer: observer) }
      .to raise_error(described_class::ObserverError) { |error| expect(error.cause.message).to eq("observer bug") }

    expect(adapter).to have_received(:call).once
    expect(invocations).to eq(2)
    expect(received.map { |event| event[:type] }).to eq(%i[response_started])
  end

  it "raises before any outbound request when the observer fails on response_started" do
    observer = ->(_event) { raise "observer bug" }

    expect { transport.call(request.merge(stream: true), observer: observer) }
      .to raise_error(described_class::ObserverError, /observer bug/)

    expect(adapter).not_to have_received(:call)
  end

  it "cancels before making an outbound request" do
    cancellation = -> { true }

    result = transport.call(request.merge(cancellation: cancellation))

    expect(adapter).not_to have_received(:call)
    expect(result).to include(status: :cancelled, error: hash_including(category: :cancelled, code: :cancelled))
  end

  it "bounds transient retries and never exposes provider error text" do
    allow(adapter).to receive(:call).and_raise(RubyLLM::RateLimitError, "secret-a was rejected")

    result = transport.call(request.merge(retry: {max_attempts: 2}))

    expect(adapter).to have_received(:call).twice
    expect(result[:error]).to include(category: :transient, code: :rate_limited, retryable: true)
    expect(result[:error].to_s).not_to include("secret-a")
  end

  it "preserves sanitized actionable provider details in the result and attempt report" do
    detail = "Function tools with reasoning_effort are not supported for gpt-5.6-luna in /v1/chat/completions. " \
      "To use function tools, use /v1/responses or set reasoning_effort to 'none'."
    body = JSON.generate(error: {message: detail})
    error = RubyLLM::BadRequestError.new(detail, response: Faraday::Response.new(status: 400, body: body))
    allow(adapter).to receive(:call).and_raise(error)

    result = transport.call(request)

    expect(result[:error]).to include(category: :invalid_request, code: :invalid_request, retryable: false)
    expect(result[:error][:message]).to include(detail)
    expect(result[:attempts]).to contain_exactly(hash_including(error: result[:error]))
  end

  it "does not expose a caller-controlled unsupported content type" do
    secret = "patient-diagnosis-HIV"
    allow(adapter).to receive(:prepare).and_raise(
      AgentHarness::Api::RubyLlmChatAdapter::UnsupportedOptionError,
      "unsupported content type: #{secret}"
    )

    result = transport.call(request)

    expect(result[:error][:message]).to eq("Chat request failed (unsupported/unsupported_capability)")
    expect(result.to_s).not_to include(secret)
  end

  it "does not expose an extracted provider message that echoes conversation content" do
    secret = "patient diagnosis: HIV"
    body = JSON.generate(error: {message: "Invalid messages[0].content: #{secret}"})
    response = Faraday::Response.new(status: 400, body: body)
    error = RubyLLM::BadRequestError.new("Invalid messages[0].content: #{secret}", response: response)
    allow(adapter).to receive(:call).and_raise(error)

    result = transport.call(request)

    expect(result[:error][:message]).to eq("Chat request failed (invalid_request/invalid_request)")
    expect(result[:attempts]).to contain_exactly(hash_including(error: result[:error]))
    expect(result.to_s).not_to include(secret)
  end

  it "does not expose parser diagnostics that quote malformed tool arguments" do
    secret = 'patient diagnosis: HIV"'
    allow(adapter).to receive(:prepare).and_raise(JSON::ParserError, "unexpected token at '#{secret}'")

    result = transport.call(request)

    expect(result[:error][:message]).to eq("Chat request failed (invalid_response/invalid_tool_arguments)")
    expect(result.to_s).not_to include(secret)
  end

  it "does not expose malformed non-JSON provider response bodies" do
    body = "upstream failed; request body: secret conversation; Authorization: Bearer very-secret-token"
    response = Faraday::Response.new(status: 400, body: body)
    allow(adapter).to receive(:call).and_raise(RubyLLM::BadRequestError.new(nil, response: response))

    result = transport.call(request)

    expect(result[:error]).to eq(
      category: :invalid_request,
      code: :invalid_request,
      http_status: 400,
      retryable: false,
      message: "Chat request failed (invalid_request/invalid_request)"
    )
    expect(result[:attempts]).to contain_exactly(hash_including(error: result[:error]))
    expect(result.to_s).not_to include("secret conversation", "very-secret-token")
  end

  it "preserves rate-limit classification when failed usage is reported" do
    allow(adapter).to receive(:prepare) do |provider_usage:, **|
      {provider_usage: provider_usage}
    end
    allow(adapter).to receive(:call) do |prepared_chat:, **, &stream|
      stream.call(type: :usage_updated, input_tokens: 10, output_tokens: 0, total_tokens: 10)
      prepared_chat.fetch(:provider_usage).call
      raise RubyLLM::RateLimitError, "rate limited"
    end

    result = transport.call(request.merge(stream: true))

    expect(result[:error]).to include(category: :transient, code: :rate_limited)
    expect(result[:usage]).to eq(input_tokens: 10, output_tokens: 0, total_tokens: 10)
  end

  it "reports every retry once with stable identity and completion-time cost" do
    events = []
    ids = %w[attempt-a attempt-b]
    accounting = {
      usage: {input_tokens: 10, output_tokens: 0, cache_read_tokens: 2},
      cost: {input: 0.001, output: 0.0, cache_read: 0.0001, total: 0.0011,
             source: :estimated, currency: "USD"},
      provider_reported: true
    }
    calls = 0
    retry_transport = described_class.new(adapter: adapter, id_generator: -> { ids.shift }, sleeper: ->(_seconds) {})
    allow(adapter).to receive(:call) do |on_accounting:, **|
      calls += 1
      on_accounting.call(accounting)
      raise RubyLLM::ServiceUnavailableError, "unavailable" if calls == 1

      {content: "ok", model: "claude-test", finish_reason: :stop,
       usage: accounting[:usage], tool_calls: []}
    end

    result = retry_transport.call(request.merge(retry: {max_attempts: 2}), observer: ->(event) { events << event })
    deliveries = events.select { |event| event[:type] == :attempt_completed }

    expect(result[:attempts].map { |attempt| attempt[:attempt_id] }).to eq(%w[attempt-a attempt-b])
    expect(result[:attempts].map { |attempt| attempt[:status] }).to eq(%i[failed succeeded])
    expect(deliveries.map { |event| event[:attempt] }).to eq(result[:attempts])
    expect(result[:usage]).to include(input_tokens: 20, output_tokens: 0, cache_read_tokens: 4)
    expect(result[:attempts].last[:cost]).to include(source: :estimated, total: 0.0011,
      priced_at: match(/Z\z/))
  end

  it "clamps a provider Retry-After delay to the default zero maximum" do
    delays = []
    delayed_transport = described_class.new(adapter: adapter, id_generator: id_generator,
      sleeper: ->(seconds) { delays << seconds })
    response = Faraday::Response.new(status: 429, response_headers: {"Retry-After" => "3600"})
    allow(adapter).to receive(:call).and_raise(
      RubyLLM::RateLimitError.new("rate limited", response: response)
    )

    delayed_transport.call(request.merge(retry: {max_attempts: 2}))

    expect(delays).to be_empty
    expect(adapter).to have_received(:call).twice
  end

  it "clamps a provider Retry-After delay to an explicit zero maximum" do
    delays = []
    delayed_transport = described_class.new(adapter: adapter, id_generator: id_generator,
      sleeper: ->(seconds) { delays << seconds })
    response = Faraday::Response.new(status: 429, response_headers: {"Retry-After" => "3600"})
    allow(adapter).to receive(:call).and_raise(
      RubyLLM::RateLimitError.new("rate limited", response: response)
    )

    delayed_transport.call(request.merge(retry: {max_attempts: 2, max_delay_seconds: 0}))

    expect(delays).to be_empty
    expect(adapter).to have_received(:call).twice
  end

  it "honors and caps a provider Retry-After delay" do
    delays = []
    delayed_transport = described_class.new(adapter: adapter, id_generator: id_generator,
      sleeper: ->(seconds) { delays << seconds })
    response = Faraday::Response.new(status: 429, response_headers: {"Retry-After" => "0.2"})
    allow(adapter).to receive(:call).and_raise(
      RubyLLM::RateLimitError.new("rate limited", response: response)
    )

    result = delayed_transport.call(request.merge(
      retry: {max_attempts: 2, base_delay_seconds: 0, max_delay_seconds: 0.1}
    ))

    expect(delays.sum).to be_within(0.001).of(0.1)
    expect(result[:error]).to include(retry_after_seconds: 0.2)
  end

  it "classifies otherwise unmapped RubyLLM errors as unknown" do
    allow(adapter).to receive(:call).and_raise(RubyLLM::Error, "model not found")

    result = transport.call(request)

    expect(result[:error]).to include(category: :unknown, code: :unclassified_provider_error, retryable: false)
  end

  it "rejects reserved authentication header overrides" do
    invalid = candidate.merge(headers: {"x-api-key" => "other-secret"})

    expect { transport.call(request.merge(candidates: [invalid])) }
      .to raise_error(ArgumentError, /reserved header/i)
    expect(adapter).not_to have_received(:call)
  end

  {
    anthropic: [:messages, {}],
    openai: [:responses, {api_key: nil}]
  }.each do |provider, (protocol, credentials)|
    it "classifies a missing #{provider} API key as an invalid credential" do
      missing_credential = candidate.merge(provider: provider, protocol: protocol, credentials: credentials)
      result = described_class.new.call(request.merge(candidates: [missing_credential]))

      expect(result).to include(status: :failed,
        error: hash_including(category: :authentication, code: :invalid_credential, retryable: false))
    end
  end
end
