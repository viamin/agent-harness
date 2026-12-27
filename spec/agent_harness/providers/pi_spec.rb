# frozen_string_literal: true

require "agent_harness/providers/pi"

RSpec.describe AgentHarness::Providers::Pi do
  def pi_fixture(name)
    File.read(File.expand_path("../../fixtures/pi/#{name}.jsonl", __dir__))
  end

  describe ".provider_name" do
    it "returns :pi" do
      expect(described_class.provider_name).to eq(:pi)
    end
  end

  describe ".binary_name" do
    it "returns pi" do
      expect(described_class.binary_name).to eq("pi")
    end
  end

  describe ".installation_contract" do
    it "exposes Pi CLI install metadata" do
      contract = described_class.installation_contract

      expect(contract).to include(
        source: :npm,
        package_name: "@mariozechner/pi-coding-agent",
        version: "0.73.1",
        binary_name: "pi"
      )
      expect(contract[:package]).to eq("@mariozechner/pi-coding-agent@0.73.1")
      expect(contract[:supported_versions]).to eq(["0.73.1"])
      expect(contract[:version_requirement]).to eq(["= 0.73.1"])
      expect(contract[:install_command]).to eq(
        ["npm", "install", "-g", "--ignore-scripts", "@mariozechner/pi-coding-agent@0.73.1"]
      )
    end

    it "rejects unsupported versions" do
      expect {
        described_class.installation_contract(version: "0.73.0")
      }.to raise_error(ArgumentError, /Unsupported Pi CLI version "0.73.0"/)
    end

    it "normalizes surrounding whitespace in supported versions" do
      contract = described_class.installation_contract(version: " 0.73.1 ")

      expect(contract[:version]).to eq("0.73.1")
      expect(contract[:install_command]).to eq(
        ["npm", "install", "-g", "--ignore-scripts", "@mariozechner/pi-coding-agent@0.73.1"]
      )
    end
  end

  describe ".firewall_requirements" do
    it "returns Pi domains" do
      requirements = described_class.firewall_requirements

      expect(requirements[:domains]).to eq(["pi.dev"])
      expect(requirements[:ip_ranges]).to eq([])
    end
  end

  describe ".instruction_file_paths" do
    it "returns Pi instruction files" do
      expect(described_class.instruction_file_paths).to eq([
        {
          path: "AGENTS.md",
          description: "Pi agent instructions",
          symlink: false
        },
        {
          path: "SYSTEM.md",
          description: "Pi system prompt override",
          symlink: false
        }
      ])
    end
  end

  describe "instance" do
    let(:mock_executor) { instance_double(AgentHarness::CommandExecutor) }

    let(:config) { AgentHarness::ProviderConfig.new(:pi) }

    subject(:provider) { described_class.new(config: config, executor: mock_executor) }

    describe "#display_name" do
      it "returns Pi Coding Agent" do
        expect(provider.display_name).to eq("Pi Coding Agent")
      end
    end

    describe "#configuration_schema" do
      it "supports api key and oauth auth modes" do
        expect(provider.configuration_schema[:auth_modes]).to eq(%i[api_key oauth])
      end
    end

    describe "#capabilities" do
      it "reports tool and JSON mode support" do
        caps = provider.capabilities

        expect(caps[:json_mode]).to be true
        expect(caps[:tool_use]).to be true
        expect(caps[:vision]).to be true
      end
    end

    describe "#execution_semantics" do
      it "declares structured noninteractive output" do
        expect(provider.execution_semantics).to include(
          output_format: :jsonl,
          non_interactive_flag: "-p"
        )
      end
    end

    describe "#send_message" do
      it "executes pi in print mode without session persistence" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["pi", "--no-session", "--mode", "json", "-p", "Hello"],
          anything
        )

        provider.send_message(prompt: "Hello")
      end

      it "passes runtime provider, model, and flags through to the CLI" do
        runtime = AgentHarness::ProviderRuntime.new(
          api_provider: "openai",
          model: "gpt-4.1",
          flags: ["--quiet-startup"]
        )

        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["pi", "--no-session", "--mode", "json", "--quiet-startup", "--provider", "openai", "--model", "gpt-4.1", "-p", "Hello"],
          anything
        )

        provider.send_message(prompt: "Hello", provider_runtime: runtime)
      end

      it "treats blank runtime provider and model overrides as absent" do
        config.provider = "anthropic"
        config.model = "claude-opus"
        runtime = AgentHarness::ProviderRuntime.new(
          api_provider: "   ",
          model: "   "
        )

        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["pi", "--no-session", "--mode", "json", "--provider", "anthropic", "--model", "claude-opus", "-p", "Hello"],
          anything
        )

        provider.send_message(prompt: "Hello", provider_runtime: runtime)
      end

      it "uses configured provider and model when runtime overrides are absent" do
        config.provider = "anthropic"
        config.model = "claude-opus"

        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["pi", "--no-session", "--mode", "json", "--provider", "anthropic", "--model", "claude-opus", "-p", "Hello"],
          anything
        )

        provider.send_message(prompt: "Hello")
      end

      it "includes configured default flags in the CLI command" do
        config.default_flags = ["--quiet-startup", "--log-level", "debug"]

        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["pi", "--no-session", "--mode", "json", "--quiet-startup", "--log-level", "debug", "-p", "Hello"],
          anything
        )

        provider.send_message(prompt: "Hello")
      end

      it "appends runtime flags after configured default flags" do
        config.default_flags = ["--provider", "anthropic", "--model", "claude-opus"]
        runtime = AgentHarness::ProviderRuntime.new(
          api_provider: "openai",
          model: "gpt-4.1",
          flags: ["--provider", "openai", "--model", "gpt-4.1"]
        )

        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          [
            "pi",
            "--no-session",
            "--mode",
            "json",
            "--provider",
            "anthropic",
            "--model",
            "claude-opus",
            "--provider",
            "openai",
            "--model",
            "gpt-4.1",
            "--provider",
            "openai",
            "--model",
            "gpt-4.1",
            "-p",
            "Hello"
          ],
          anything
        )

        provider.send_message(prompt: "Hello", provider_runtime: runtime)
      end

      it "prefers runtime provider and model over configured defaults" do
        config.provider = "anthropic"
        config.model = "claude-opus"
        runtime = AgentHarness::ProviderRuntime.new(
          api_provider: "openai",
          model: "gpt-4.1"
        )

        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["pi", "--no-session", "--mode", "json", "--provider", "openai", "--model", "gpt-4.1", "-p", "Hello"],
          anything
        )

        provider.send_message(prompt: "Hello", provider_runtime: runtime)
      end

      it "disables tools when requested" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["pi", "--no-session", "--mode", "json", "--no-tools", "-p", "Hello"],
          anything
        )

        provider.send_message(prompt: "Hello", tools: :none)
      end

      it "returns assistant text and usage from direct execution" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: pi_fixture("single_turn"), stderr: "", exit_code: 0, duration: 1.0
          )
        )

        response = provider.send_message(prompt: "Hello")

        expect(response.output).to eq("OK")
        expect(response.tokens).to eq(input: 100, output: 2, total: 102)
      end
    end

    describe "#plan_execution and #parse_container_output" do
      it "plans JSON mode while preserving model and tool controls" do
        config.provider = "anthropic"
        config.model = "claude-opus"

        plan = provider.plan_execution(prompt: "Hello", tools: :none)

        expect(plan[:command]).to eq(
          ["pi", "--no-session", "--mode", "json", "--provider", "anthropic",
            "--model", "claude-opus", "--no-tools", "-p", "Hello"]
        )
      end

      it "parses a single completed assistant response" do
        response = provider.parse_container_output(
          stdout: pi_fixture("single_turn"), stderr: "", exit_code: 0, duration: 1
        )

        expect(response.output).to eq("OK")
        expect(response.tokens).to eq(input: 100, output: 2, total: 102)
        expect(response.metadata).to include(session_id: "pi-session-single", num_turns: 1)
      end

      it "counts each completed response once and preserves cache breakdown" do
        response = provider.parse_container_output(
          stdout: pi_fixture("multi_turn_cache_and_repeats"), exit_code: 0
        )

        expect(response.output).to eq("Done")
        expect(response.tokens).to eq(input: 135, output: 9, total: 144)
        expect(response.metadata).to include(
          cache_read_tokens: 30, cache_write_tokens: 5, num_turns: 2
        )
        expect(response.metadata.to_s).not_to include("credential", "raw tool payload", "tool-secret")
      end

      it "leaves missing usage unknown" do
        response = provider.parse_container_output(stdout: pi_fixture("missing_usage"))

        expect(response.output).to eq("No usage supplied")
        expect(response.tokens).to be_nil
      end

      it "preserves structured assistant errors and reported usage" do
        response = provider.parse_container_output(stdout: pi_fixture("error"), exit_code: 0)

        expect(response.error).to eq("Provider request failed")
        expect(response.tokens).to eq(input: 14, output: 0, total: 14)
        expect(response).to be_failed
      end

      it "returns partial text without counting an incomplete response" do
        response = provider.parse_container_output(stdout: pi_fixture("truncated"), exit_code: 1)

        expect(response.output).to eq("Partial answer")
        expect(response.tokens).to be_nil
        expect(response.error).not_to be_nil
      end

      it "retains compatibility with plain text output" do
        response = provider.parse_container_output(stdout: "OK", stderr: "", exit_code: 0, duration: 1)

        expect(response.output).to eq("OK")
        expect(response.tokens).to be_nil
        expect(response).to be_success
      end
    end
  end
end
