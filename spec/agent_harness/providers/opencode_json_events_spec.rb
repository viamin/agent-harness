# frozen_string_literal: true

RSpec.describe AgentHarness::Providers::Opencode do
  # Fixtures hold the raw JSON event envelope emitted by the pinned OpenCode
  # CLI 1.19.6 (`opencode run --format json`): one JSON object per line with
  # `type`, `timestamp`, `sessionID` and either `part` or `error`.
  #
  # Provenance:
  #   * single_step, cache_usage, multi_step_with_tool, multiple_text_parts,
  #     reasoning_part, structured_error and partial_usage_then_error are
  #     captures of the pinned 1.19.6 binary driven against a loopback mock
  #     Anthropic server (no provider credentials, no external network).
  #     Only volatile values are normalized: session, message and part ids,
  #     timestamps, the reported cost, the mock server's response headers and
  #     its URL. Event types, part types, text, tool payloads and token
  #     payloads are kept exactly as the CLI wrote them.
  #   * reasoning_part was captured with `--thinking`, the only flag that makes
  #     the CLI emit `reasoning` events.
  #   * absent_usage, absent_usage_no_tokens_field, reasoning_usage and
  #     duplicated_step_finish are documented transformations of those
  #     captures, because the CLI does not emit them for the mocked provider:
  #     a run that ends before the step finishes reports no usage, the
  #     step-finish payload always carries the usage fields, the reasoning
  #     count is only non-zero for providers that report reasoning tokens
  #     separately, and the terminal step-finish event is only re-emitted when
  #     the same part is published twice.
  #   * malformed_and_unrelated additionally appends a non-JSON line, a blank
  #     line, an unrelated JSON object and an unknown event type.

  let(:mock_executor) { instance_double(AgentHarness::CommandExecutor) }

  subject(:provider) { described_class.new(executor: mock_executor) }

  def fixture(name)
    File.read(File.expand_path("../../fixtures/opencode/#{name}.jsonl", __dir__))
  end

  describe "#parse_container_output" do
    it "reports normalized single-step usage with the assistant text" do
      response = provider.parse_container_output(stdout: fixture("single_step"), duration: 0.5)

      expect(response).to be_success
      expect(response.output).to eq("OK")
      expect(response.tokens).to eq(input: 42, output: 17, total: 59)
      expect(response.metadata[:session_id]).to eq("ses_fixture00000000000000000001")
      expect(response.metadata[:num_turns]).to eq(1)
    end

    it "sums per-step usage across a multi-step tool session" do
      response = provider.parse_container_output(stdout: fixture("multi_step_with_tool"), duration: 2.5)

      expect(response).to be_success
      expect(response.output).to eq("OK")
      expect(response.tokens).to eq(input: 203, output: 43, total: 246)
      expect(response.metadata[:num_turns]).to eq(2)
    end

    it "folds cache tokens into the reported input" do
      response = provider.parse_container_output(stdout: fixture("cache_usage"), duration: 1.0)

      expect(response).to be_success
      expect(response.tokens).to eq(input: 54, output: 17, total: 71)
      expect(response.metadata[:cache_read_tokens]).to eq(5)
      expect(response.metadata[:cache_write_tokens]).to eq(7)
      expect(response.metadata[:reasoning_tokens]).to eq(0)
    end

    it "folds reasoning tokens into the reported output" do
      response = provider.parse_container_output(stdout: fixture("reasoning_usage"), duration: 1.0)

      expect(response).to be_success
      expect(response.tokens).to eq(input: 54, output: 26, total: 80)
      expect(response.metadata[:reasoning_tokens]).to eq(9)
    end

    it "keeps the reported totals consistent with the CLI's own accounting" do
      response = provider.parse_container_output(stdout: fixture("multi_step_with_tool"), duration: 2.5)

      expect(response.tokens[:input] + response.tokens[:output]).to eq(response.tokens[:total])
    end

    it "counts a re-emitted terminal step-finish aggregate once" do
      response = provider.parse_container_output(stdout: fixture("duplicated_step_finish"), duration: 2.5)

      expect(response).to be_success
      expect(response.tokens).to eq(input: 203, output: 43, total: 246)
      expect(response.metadata[:num_turns]).to eq(2)
    end

    it "keeps usage unknown when no step reports tokens" do
      response = provider.parse_container_output(stdout: fixture("absent_usage"), duration: 0.5)

      expect(response).to be_success
      expect(response.output).to eq("OK")
      expect(response.tokens).to be_nil
    end

    it "keeps usage unknown when the step-finish part has no tokens field" do
      response = provider.parse_container_output(stdout: fixture("absent_usage_no_tokens_field"), duration: 0.5)

      expect(response).to be_success
      expect(response.tokens).to be_nil
    end

    it "joins multiple assistant text parts in stream order" do
      response = provider.parse_container_output(stdout: fixture("multiple_text_parts"), duration: 1.0)

      expect(response).to be_success
      expect(response.output).to eq("First block.\nSecond block.")
      expect(response.tokens).to eq(input: 42, output: 17, total: 59)
    end

    it "keeps reasoning parts out of the assistant output" do
      response = provider.parse_container_output(stdout: fixture("reasoning_part"), duration: 1.0)

      expect(response).to be_success
      expect(response.output).to eq("OK")
      expect(response.output).not_to include("Let me think briefly.")
      expect(response.tokens).to eq(input: 42, output: 17, total: 59)
    end

    it "ignores malformed and unrelated events while preserving assistant text and usage" do
      response = provider.parse_container_output(stdout: fixture("malformed_and_unrelated"), duration: 1.0)

      expect(response).to be_success
      expect(response.output).to eq("OK")
      expect(response.tokens).to eq(input: 42, output: 17, total: 59)
    end

    it "preserves structured errors alongside a nonzero exit" do
      response = provider.parse_container_output(stdout: fixture("structured_error"), exit_code: 1, duration: 1.0)

      expect(response).to be_failed
      expect(response.error).to include("invalid x-api-key")
      expect(response.tokens).to be_nil
    end

    it "keeps usage from completed steps when a later step fails" do
      response = provider.parse_container_output(stdout: fixture("partial_usage_then_error"), exit_code: 1, duration: 1.0)

      expect(response).to be_failed
      expect(response.error).to include("invalid x-api-key")
      expect(response.tokens).to eq(input: 101, output: 21, total: 122)
    end

    it "derives the error from combined streams on nonzero exit without event errors" do
      response = provider.parse_container_output(
        stdout: "plain failure detail", stderr: "rate limit exceeded", exit_code: 1, duration: 0.2
      )

      expect(response).to be_failed
      expect(response.error).to eq("rate limit exceeded\nplain failure detail")
      expect(response.tokens).to be_nil
    end

    it "preserves non-JSON CLI output unchanged without inventing usage" do
      response = provider.parse_container_output(stdout: "response", duration: 1.0)

      expect(response).to be_success
      expect(response.output).to eq("response")
      expect(response.tokens).to be_nil
    end

    it "does not leak the event envelope into the assistant output" do
      response = provider.parse_container_output(stdout: fixture("structured_error"), exit_code: 1, duration: 1.0)

      expect(response.output).to eq("")
    end

    it "combines structured event errors with stream errors on nonzero exit" do
      response = provider.parse_container_output(
        stdout: fixture("structured_error"), stderr: "additional stderr detail", exit_code: 1, duration: 1.0
      )

      expect(response).to be_failed
      expect(response.error).to include("invalid x-api-key")
      expect(response.error).to include("additional stderr detail")
    end
  end

  describe "#plan_execution" do
    it "requests structured JSON CLI events" do
      plan = provider.plan_execution(prompt: "Do the work")

      expect(plan[:command]).to eq(["opencode", "run", "--format", "json"])
      expect(plan[:stdin_data]).to eq("Do the work")
    end

    it "keeps runtime flags after the JSON format flag" do
      runtime = AgentHarness::ProviderRuntime.new(
        model: "zai-coding-plan/glm-4.7",
        flags: ["--session", "session-123", "--agent", "repair"]
      )

      plan = provider.plan_execution(prompt: "Do the work", provider_runtime: runtime)

      expect(plan[:command]).to eq(
        ["opencode", "run", "--format", "json", "--session", "session-123", "--agent", "repair"]
      )
    end

    it "requests structured JSON events for tool-free text requests" do
      plan = provider.plan_execution(prompt: "Assess the evidence", tools: :none)

      expect(plan[:command]).to include("--format", "json")
      expect(plan[:command]).to include("--title", "Agent Harness text request")
      expect(plan[:command][plan[:command].index("--agent") + 1]).to match(/\Aagent-harness-text-[0-9a-f]{32}\z/)
    end
  end

  describe "#execution_semantics" do
    it "declares the JSON event transport" do
      expect(provider.execution_semantics[:output_format]).to eq(:json)
    end
  end

  describe "#capabilities" do
    it "does not conflate CLI event transport with a structured-answer capability" do
      expect(provider.capabilities[:json_mode]).to be false
    end
  end

  describe "#smoke_test" do
    it "accepts the assistant text carried by the JSON event envelope" do
      allow(mock_executor).to receive(:execute).and_return(
        AgentHarness::CommandExecutor::Result.new(
          stdout: fixture("single_step"), stderr: "", exit_code: 0, duration: 0.1
        )
      )

      result = provider.smoke_test(timeout: 2, provider_runtime: {
        model: "zai-coding-plan/glm-5.3", api_provider: "zai-coding-plan"
      })

      expect(result[:ok]).to be true
      expect(result[:status]).to eq("ok")
    end
  end

  describe "token accounting" do
    it "records the normalized usage once" do
      tracker = AgentHarness.token_tracker
      tracker.clear!
      allow(mock_executor).to receive(:execute).and_return(
        AgentHarness::CommandExecutor::Result.new(
          stdout: fixture("duplicated_step_finish"), stderr: "", exit_code: 0, duration: 0.1
        )
      )

      provider.send_message(prompt: "Do the work")

      summary = tracker.summary
      expect(summary[:total_input_tokens]).to eq(203)
      expect(summary[:total_output_tokens]).to eq(43)
      expect(summary[:total_tokens]).to eq(246)
    end
  end
end
