# frozen_string_literal: true

RSpec.describe AgentHarness::ProviderHealthCheck do
  let(:registry) { AgentHarness::Providers::Registry.instance }

  before do
    registry.reset!
    allow_any_instance_of(AgentHarness::CommandExecutor).to receive(:which) do |_executor, binary|
      case binary
      when "test-cli", "provider-a", "canonical-cli", "claude", "subset-safe-cli",
           "optional-keyword-cli", "custom-health-cli"
        "/tmp/#{binary}"
      end
    end
  end

  describe ".check" do
    context "when provider is not registered" do
      it "returns error status" do
        result = described_class.check(:nonexistent)

        expect(result[:name]).to eq(:nonexistent)
        expect(result[:status]).to eq("error")
        expect(result[:message]).to eq("Provider not registered")
        expect(result[:latency_ms]).to be_a(Integer)
      end
    end

    context "when provider CLI is not available" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              false
            end
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow_any_instance_of(AgentHarness::CommandExecutor).to receive(:which).with("test-cli").and_return(nil)
      end

      it "returns error status when .available? returns false" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("error")
        expect(result[:message]).to include("not available")
        expect(result[:message]).to include("available? returned false")
        expect(result[:error_category]).to eq(:installation)
        expect(result[:check]).to eq(:availability)
      end

      it "still runs host preflight when provider_runtime is an empty hash" do
        result = described_class.check(:test_provider, provider_runtime: {})

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("error")
        expect(result[:message]).to include("not available")
        expect(result[:error_category]).to eq(:installation)
        expect(result[:check]).to eq(:availability)
      end

      it "still runs host preflight when provider_runtime only contains local overrides" do
        result = described_class.check(:test_provider, provider_runtime: {model: "runtime-only"})

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("error")
        expect(result[:message]).to include("not available")
        expect(result[:error_category]).to eq(:installation)
        expect(result[:check]).to eq(:availability)
      end
    end

    context "when Codex-style model rejection recovery is available" do
      let(:smoke_results) { [] }
      let(:captured_runtimes) { [] }
      let(:captured_smoke_timeouts) { [] }
      let(:captured_discovery_timeouts) { [] }
      let(:provider_class) do
        results = smoke_results
        runtimes = captured_runtimes
        smoke_timeouts = captured_smoke_timeouts
        discovery_timeouts = captured_discovery_timeouts

        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          define_method(:smoke_test) do |timeout: nil, provider_runtime: nil|
            runtimes << AgentHarness::ProviderRuntime.wrap(provider_runtime)
            smoke_timeouts << timeout
            results.shift
          end

          define_method(:resolve_model_rejection_recovery) do |failure:, provider_runtime:, env:, timeout:|
            return unless failure[:error_category] == :subscription_model_rejected

            discovery_timeouts << timeout
            {
              rejection: {type: :subscription_model_rejected, model: "gpt-5.4", auth_mode: :subscription},
              discovery: {
                status: :available,
                recommended_model_id: "gpt-5.2-codex",
                source: :codex_app_server_model_list
              },
              provider_runtime: AgentHarness::ProviderRuntime.new(model: "gpt-5.2-codex"),
              message: "retrying with gpt-5.2-codex"
            }
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "retries preflight once with the discovered alternative and reports the executed model" do
        smoke_results << {
          ok: false,
          status: "error",
          message: "The 'gpt-5.4' model is not supported when using Codex with a ChatGPT account.",
          error_category: :subscription_model_rejected,
          model: "gpt-5.4"
        }
        smoke_results << {
          ok: true,
          status: "ok",
          message: "Smoke test passed",
          error_category: nil,
          model: "gpt-5.2-codex"
        }

        result = described_class.check(:test_provider)

        expect(result[:status]).to eq("ok")
        expect(result[:model]).to eq("gpt-5.2-codex")
        expect(result[:recovery]).to include(outcome: :recovered)
        expect(result.dig(:recovery, :rejection, :model)).to eq("gpt-5.4")
        expect(captured_runtimes.map { |runtime| runtime&.model }).to eq([nil, "gpt-5.2-codex"])
      end

      it "continues normal fallback when the alternative is also rejected" do
        2.times do |index|
          smoke_results << {
            ok: false,
            status: "error",
            message: "rejected #{index}",
            error_category: :subscription_model_rejected,
            model: (index.zero? ? "gpt-5.4" : "gpt-5.2-codex")
          }
        end

        result = described_class.check(:test_provider)

        expect(result[:status]).to eq("error")
        expect(result[:error_category]).to eq(:subscription_model_rejected)
        expect(result[:model]).to eq("gpt-5.2-codex")
        expect(result[:recovery]).to include(outcome: :unrecovered)
        expect(captured_runtimes.map { |runtime| runtime&.model }).to eq([nil, "gpt-5.2-codex"])
      end

      it "preserves the provider contract timeout on recovery when the caller timeout is shorter" do
        provider_class.define_method(:smoke_test_contract) do
          {prompt: "Reply with OK", timeout: 30}
        end
        smoke_results << {
          ok: false,
          status: "error",
          message: "model rejected",
          error_category: :subscription_model_rejected,
          model: "gpt-5.4"
        }
        smoke_results << {
          ok: true,
          status: "ok",
          message: "Smoke test passed",
          error_category: nil,
          model: "gpt-5.2-codex"
        }

        result = described_class.check(:test_provider, timeout: 5)

        expect(result[:status]).to eq("ok")
        expect(captured_smoke_timeouts).to eq([nil, nil])
        expect(captured_discovery_timeouts).to eq([5])
      end

      it "preserves the rejection category when discovery finds no replacement" do
        smoke_results << {
          ok: false,
          status: "error",
          message: "The 'gpt-5.4' model is not supported when using Codex with a ChatGPT account.",
          error_category: :subscription_model_rejected,
          model: "gpt-5.4"
        }
        provider_class.define_method(:resolve_model_rejection_recovery) do |**|
          {
            rejection: {type: :subscription_model_rejected, model: "gpt-5.4", auth_mode: :subscription},
            discovery: {status: :unavailable, reason: :no_compatible_model},
            provider_runtime: nil,
            message: "no compatible model found"
          }
        end

        result = described_class.check(:test_provider)

        expect(result[:status]).to eq("error")
        expect(result[:error_category]).to eq(:subscription_model_rejected)
        expect(result[:model]).to eq("gpt-5.4")
        expect(result[:recovery]).to include(outcome: :unrecovered)
        expect(captured_runtimes.map { |runtime| runtime&.model }).to eq([nil])
      end
    end

    context "when .available? returns true but executor cannot find binary" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow_any_instance_of(AgentHarness::CommandExecutor).to receive(:which).with("test-cli").and_return(nil)
      end

      it "returns error status with CLI not found message" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("error")
        expect(result[:message]).to include("test-cli")
        expect(result[:message]).to include("not found in PATH")
        expect(result[:error_category]).to eq(:installation)
        expect(result[:check]).to eq(:availability)
      end
    end

    context "when authentication fails" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: false, expires_at: nil, error: "Invalid API key"})
      end

      it "returns error status with auth message" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("error")
        expect(result[:message]).to eq("Invalid API key")
        expect(result[:error_category]).to eq(:authentication)
        expect(result[:check]).to eq(:authentication)
      end
    end

    context "when provider health check reports unhealthy" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def health_status
            {healthy: false, message: "Endpoint unreachable"}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "returns degraded status" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Endpoint unreachable")
        expect(result[:error_category]).to eq(:transient)
        expect(result[:check]).to eq(:provider_health)
      end
    end

    context "when provider config validation fails" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def validate_config
            {valid: false, errors: ["Missing model name"]}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "returns degraded status with config errors" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to include("Missing model name")
        expect(result[:error_category]).to eq(:configuration)
        expect(result[:check]).to eq(:configuration)
      end
    end

    context "when provider config validation fails with nil errors" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def validate_config
            {valid: false, errors: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "returns degraded status with a fallback message" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Configuration issues: check provider configuration")
        expect(result[:error_category]).to eq(:configuration)
      end
    end

    context "when all checks pass" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "returns ok status" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("ok")
        expect(result[:message]).to eq(
          "Registered, authenticated, and smoke test passed (health/config checks use defaults)"
        )
        expect(result[:check]).to eq(:smoke_test)
        expect(result[:latency_ms]).to be_a(Integer)
        expect(result[:latency_ms]).to be >= 0
      end
    end

    context "when provider preflight fails" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def preflight_check(env:, timeout: 10)
            {
              healthy: false,
              reason: "API base URL is unreachable",
              error_category: :transient,
              reset_at: Time.utc(2026, 11, 1),
              diagnostics: {category: :transient, code: :service_unavailable, http_status: 503,
                            retryable: true, stage: :provider_request}
            }
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "returns an error with the structured preflight reason" do
        result = described_class.check(:test_provider)

        expect(result[:status]).to eq("error")
        expect(result[:message]).to eq("API base URL is unreachable")
        expect(result[:error_category]).to eq(:transient)
        expect(result[:check]).to eq(:preflight)
        expect(result[:reset_at]).to eq(Time.utc(2026, 11, 1))
        expect(result[:diagnostics]).to eq(
          category: :transient, code: :service_unavailable, http_status: 503,
          retryable: true, stage: :provider_request
        )
      end
    end

    context "when provider API preflight succeeds but CLI smoke times out" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name = :test_provider
            def binary_name = "test-cli"
            def available? = true
          end

          def preflight_check(env:, timeout: 10)
            {
              healthy: true,
              preflight: :performed,
              diagnostics: {
                category: :success, code: :provider_check_succeeded, status: :succeeded,
                retryable: false, operation: :chat, stage: :provider_request
              }
            }
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {
              ok: false, status: "error", message: "CLI smoke timed out", error_category: :timeout,
              diagnostics: {
                category: :timeout, code: :timeout, status: :failed, retryable: true,
                operation: :cli_smoke, stage: :cli_execution, output_received: false
              }
            }
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "keeps provider-request success separate from bounded CLI-stage evidence" do
        result = described_class.check(:test_provider)

        expect(result).to include(status: "error", error_category: :timeout, check: :smoke_test)
        expect(result[:preflight_diagnostics]).to include(
          status: :succeeded, operation: :chat, stage: :provider_request
        )
        expect(result[:diagnostics]).to include(
          status: :failed, code: :timeout, operation: :cli_smoke,
          stage: :cli_execution, output_received: false
        )
      end
    end

    context "when provider runtime includes request-scoped overrides" do
      let(:captured_env) { [] }
      let(:captured_timeout) { [] }
      let(:provider_class) do
        env_values = captured_env
        timeout_values = captured_timeout

        klass = Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end

        klass.define_method(:preflight_check) do |env:, timeout: 10|
          env_values << env
          timeout_values << timeout
          {healthy: true}
        end

        klass
      end

      before do
        registry.register(:test_provider, provider_class)
      end

      before do
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "still runs provider preflight for local checks" do
        result = described_class.check(
          :test_provider,
          timeout: 9,
          provider_runtime: {env: {"OPENAI_API_KEY" => "sk-test-key"}, base_url: "https://proxy.internal"}
        )

        expect(result[:status]).to eq("ok")
        expect(captured_timeout).to eq([9])
        expect(captured_env).to eq([{"OPENAI_API_KEY" => "sk-test-key"}])
      end
    end

    context "when provider_runtime supplies auth overrides" do
      let(:captured_env) { [] }
      let(:provider_class) do
        env_values = captured_env

        klass = Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end

        klass.define_method(:preflight_check) do |env:, timeout: 10|
          env_values << env
          {healthy: true}
        end

        klass
      end

      before do
        registry.register(:test_provider, provider_class)
      end

      it "skips host auth checks but still runs runtime-aware provider preflight" do
        expect(AgentHarness::Authentication).not_to receive(:auth_status)

        result = described_class.check(
          :test_provider,
          provider_runtime: {env: {"OPENAI_API_KEY" => "sk-runtime-key"}, base_url: "https://proxy.internal"}
        )

        expect(result[:status]).to eq("ok")
        expect(result[:message]).to eq("Smoke test passed using the supplied execution context")
        expect(captured_env).to eq([{"OPENAI_API_KEY" => "sk-runtime-key"}])
      end
    end

    context "when the provider does not publish a smoke-test contract" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "returns degraded without attempting a smoke test" do
        result = described_class.check(:test_provider)

        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq(
          "Registered and authenticated; health/config checks use defaults and smoke test is unavailable"
        )
        expect(result[:error_category]).to eq(:configuration)
        expect(result[:check]).to eq(:smoke_test)
      end
    end

    context "when checking a provider through an alias with canonical-only config" do
      let(:provider_class) do
        Class.new do
          include AgentHarness::Providers::Adapter

          class << self
            def provider_name = :canonical_provider
            def binary_name = "canonical-cli"
            def available? = true
          end

          def initialize(config: nil)
            @config = config
          end

          def auth_status
            {valid: true, expires_at: nil, error: nil}
          end

          def health_status
            message = if @config&.name == :canonical_provider
              "healthy"
            else
              "missing canonical config"
            end

            {
              healthy: @config&.name == :canonical_provider,
              message: message
            }
          end
        end
      end

      before do
        registry.register(:canonical_provider, provider_class, aliases: [:provider_alias])
        AgentHarness.configuration.providers[:canonical_provider] =
          AgentHarness::ProviderConfig.new(:canonical_provider)
      end

      after do
        AgentHarness.configuration.providers.delete(:canonical_provider)
      end

      it "uses the canonical config fallback for runtime provider checks" do
        result = described_class.check(:provider_alias)

        expect(result[:name]).to eq(:provider_alias)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Health and config checks passed (smoke test unavailable)")
      end
    end

    context "when checking a custom provider registered under a non-canonical provider name" do
      let(:provider_class) do
        Class.new do
          include AgentHarness::Providers::Adapter

          class << self
            def provider_name = :claude
            def binary_name = "claude"
            def available? = true
          end

          def initialize(config: nil)
            @config = config
          end

          def auth_status
            {valid: @config.nil? || @config.name != :claude, expires_at: nil, error: nil}
          end

          def health_status
            {
              healthy: @config.nil? || @config.name != :claude,
              message: (@config.nil? || @config.name != :claude) ? "provider ready" : "wrong config"
            }
          end
        end
      end

      before do
        registry.register(:custom_health_provider, provider_class)
        AgentHarness.configuration.providers[:claude] =
          AgentHarness::ProviderConfig.new(:claude)
      end

      after do
        registry.reset!
        AgentHarness.configuration.providers.delete(:claude)
      end

      it "uses requested/canonical config only and ignores provider-name config" do
        result = described_class.check(:custom_health_provider)

        expect(result[:name]).to eq(:custom_health_provider)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Health and config checks passed (smoke test unavailable)")
      end
    end

    context "when provider overrides health_status" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def health_status
            {healthy: true, message: "Endpoint reachable"}
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "returns ok with 'All checks passed' message" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("ok")
        expect(result[:message]).to eq("All checks passed")
      end
    end

    context "when provider only accepts the config constructor keyword subset" do
      let(:provider_class) do
        Class.new do
          include AgentHarness::Providers::Adapter

          class << self
            def provider_name = :subset_safe_provider
            def binary_name = "subset-safe-cli"
            def available? = true
          end

          def initialize(config: nil)
            @config = config
          end

          def health_status
            {healthy: @config.name == :subset_safe_provider, message: "Endpoint reachable"}
          end
        end
      end

      before do
        AgentHarness.configuration.providers[:subset_safe_provider] =
          AgentHarness::ProviderConfig.new(:subset_safe_provider)
        registry.register(:subset_safe_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:subset_safe_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      after do
        AgentHarness.configuration.providers.delete(:subset_safe_provider)
      end

      it "builds the provider with the supported keyword subset" do
        result = described_class.check(:subset_safe_provider)

        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Health and config checks passed (smoke test unavailable)")
      end
    end

    context "when provider accepts supported keywords plus extra optional keywords" do
      let(:provider_class) do
        Class.new do
          include AgentHarness::Providers::Adapter

          class << self
            def provider_name = :optional_keyword_provider
            def binary_name = "optional-keyword-cli"
            def available? = true
          end

          def initialize(config: nil, timeout: 30)
            @config = config
            @timeout = timeout
          end

          def health_status
            {
              healthy: @config.name == :optional_keyword_provider && @timeout == 30,
              message: "Endpoint reachable"
            }
          end
        end
      end

      before do
        AgentHarness.configuration.providers[:optional_keyword_provider] =
          AgentHarness::ProviderConfig.new(:optional_keyword_provider)
        registry.register(:optional_keyword_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:optional_keyword_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      after do
        AgentHarness.configuration.providers.delete(:optional_keyword_provider)
      end

      it "builds the provider without passing unsupported kwargs" do
        result = described_class.check(:optional_keyword_provider)

        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Health and config checks passed (smoke test unavailable)")
      end
    end

    context "when auth status check is not implemented" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: false, expires_at: nil, error: "Auth status check not implemented for test_provider"})
      end

      it "returns degraded status but continues through health and config checks" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Auth status check not implemented; health, config, and smoke tests passed")
      end
    end

    context "when auth status returns explicit implemented: false flag" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: false, expires_at: nil, implemented: false, error: nil})
      end

      it "returns degraded status via explicit flag" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Auth status check not implemented; health, config, and smoke tests passed")
      end
    end

    context "when auth status returns explicit reason: :not_implemented flag" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: false, expires_at: nil, reason: :not_implemented, error: nil})
      end

      it "returns degraded status via explicit reason flag" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Auth status check not implemented; health, config, and smoke tests passed")
      end
    end

    context "when auth is not implemented but health check fails" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def health_status
            {healthy: false, message: "Endpoint unreachable"}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: false, expires_at: nil, error: "Auth status check not implemented for test_provider"})
      end

      it "surfaces the health check failure instead of just auth degraded" do
        result = described_class.check(:test_provider)

        expect(result[:name]).to eq(:test_provider)
        expect(result[:status]).to eq("degraded")
        expect(result[:message]).to eq("Endpoint unreachable")
      end
    end

    context "when the provider smoke test fails with a normalized category" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            @seen_timeout = timeout
            @seen_provider_runtime = provider_runtime
            {
              ok: false,
              status: "error",
              message: "Rate limit exceeded",
              error_category: :rate_limited
            }
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "maps adapter taxonomy categories onto the public health-check vocabulary" do
        result = described_class.check(:test_provider, timeout: 7, provider_runtime: {model: "test-model"})

        expect(result[:status]).to eq("error")
        expect(result[:message]).to eq("Rate limit exceeded")
        expect(result[:error_category]).to eq(:rate_limit)
        expect(result[:check]).to eq(:smoke_test)
      end
    end

    context "when the provider smoke test fails with a platform loader error" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {
              ok: false,
              status: "error",
              message: "Dynamic loader not found: /lib64/ld-linux-x86-64.so.2",
              error_category: nil
            }
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "returns an installation error category" do
        result = described_class.check(:test_provider, timeout: 7)

        expect(result[:status]).to eq("error")
        expect(result[:message]).to eq("Dynamic loader not found: /lib64/ld-linux-x86-64.so.2")
        expect(result[:error_category]).to eq(:installation)
        expect(result[:check]).to eq(:smoke_test)
      end
    end

    context "when smoke test returns quota_exceeded" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {
              ok: false,
              status: "error",
              message: "Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-05-18 11:22:32",
              error_category: :quota_exceeded
            }
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "normalizes quota_exceeded to :quota in check_provider" do
        result = described_class.check(:test_provider, timeout: 7)

        expect(result[:status]).to eq("error")
        expect(result[:error_category]).to eq(:quota)
        expect(result[:check]).to eq(:smoke_test)
      end
    end

    context "when a custom executor is provided" do
      let(:custom_executor) { instance_double(AgentHarness::CommandExecutor) }
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            attr_reader :last_executor, :last_provider_runtime, :last_timeout

            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              false
            end
          end

          def health_status
            {healthy: false, message: "Host auth check should not run here"}
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            self.class.instance_variable_set(:@last_executor, executor)
            self.class.instance_variable_set(:@last_provider_runtime, provider_runtime)
            self.class.instance_variable_set(:@last_timeout, timeout)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
      end

      it "skips host-only preflight checks and runs the smoke test through the supplied executor" do
        expect(AgentHarness::Authentication).not_to receive(:auth_status)

        result = described_class.check(
          :test_provider,
          timeout: 9,
          executor: custom_executor,
          provider_runtime: {model: "runtime-model"}
        )

        expect(result[:status]).to eq("ok")
        expect(result[:message]).to eq("Smoke test passed using the supplied execution context")
        expect(provider_class.last_executor).to eq(custom_executor)
        # When the provider overrides smoke_test without a contract,
        # the health-check timeout is forwarded so the override can
        # honour it instead of running without any limit.
        expect(provider_class.last_timeout).to eq(9)
        expect(provider_class.last_provider_runtime).to eq({model: "runtime-model"})
      end
    end

    context "when provider contract timeout exceeds health-check timeout" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            attr_reader :last_timeout

            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end

            def smoke_test_contract
              {prompt: "Reply with exactly OK.", expected_output: "OK", timeout: 45, require_output: true}
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            self.class.instance_variable_set(:@last_timeout, timeout)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "does not forward the health-check timeout to smoke_test" do
        described_class.check(:test_provider, timeout: 5)

        # smoke_test receives nil so it can use its own contract timeout (45s)
        expect(provider_class.last_timeout).to be_nil
      end

      it "extends the outer timeout to honor the contract timeout" do
        received_timeout = nil
        allow(Timeout).to receive(:timeout).and_wrap_original do |original, timeout, &block|
          received_timeout = timeout
          original.call(timeout, &block)
        end

        described_class.check(:test_provider, timeout: 5)

        # Outer timeout should be max(5, 45) = 45
        expect(received_timeout).to eq(45)
      end
    end

    context "when caller timeout exceeds contract timeout" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            attr_reader :last_timeout

            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end

            def smoke_test_contract
              {prompt: "Reply with exactly OK.", expected_output: "OK", timeout: 30, require_output: true}
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            self.class.instance_variable_set(:@last_timeout, timeout)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "forwards the caller timeout to smoke_test when it exceeds the contract timeout" do
        described_class.check(:test_provider, timeout: 60)

        # smoke_test receives 60 because 60 > contract timeout (30)
        expect(provider_class.last_timeout).to eq(60)
      end
    end

    context "when the smoke test contract timeout is malformed" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            attr_reader :last_timeout

            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end

            def smoke_test_contract
              {prompt: "Reply with exactly OK.", expected_output: "OK", timeout: "30", require_output: true}
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            self.class.instance_variable_set(:@last_timeout, timeout)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "treats the contract timeout as absent and avoids comparing incompatible types" do
        expect { described_class.check(:test_provider, timeout: 60) }.not_to raise_error

        # smoke_test receives nil so the contract remains the source of truth
        # when it exists, even if its timeout metadata is malformed.
        expect(provider_class.last_timeout).to be_nil
      end
    end

    context "when a local CommandExecutor subclass is provided explicitly" do
      let(:logging_executor_class) do
        Class.new(AgentHarness::CommandExecutor) do
          def which(binary)
            return "/tmp/#{binary}" if binary == "test-cli"

            super
          end
        end
      end
      let(:logging_executor) { logging_executor_class.new }
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            attr_reader :last_executor

            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              false
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            self.class.instance_variable_set(:@last_executor, executor)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "runs host preflight against the supplied executor" do
        result = described_class.check(:test_provider, executor: logging_executor)

        expect(result[:status]).to eq("ok")
        expect(result[:message]).to eq(
          "Registered, authenticated, and smoke test passed (health/config checks use defaults)"
        )
        expect(provider_class.last_executor).to eq(logging_executor)
      end
    end

    context "when a non-host executor is configured globally" do
      let(:container_executor) { AgentHarness::DockerCommandExecutor.allocate }
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            attr_reader :last_executor

            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              false
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            self.class.instance_variable_set(:@last_executor, executor)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness.configuration).to receive(:command_executor).and_return(container_executor)
      end

      it "skips host-only preflight checks and uses the configured executor for the smoke test" do
        expect(AgentHarness::Authentication).not_to receive(:auth_status)

        result = described_class.check(:test_provider)

        expect(result[:status]).to eq("ok")
        expect(result[:message]).to eq("Smoke test passed using the supplied execution context")
        expect(provider_class.last_executor).to eq(container_executor)
      end
    end

    context "when a local CommandExecutor subclass is configured globally" do
      let(:logging_executor_class) { Class.new(AgentHarness::CommandExecutor) }
      let(:logging_executor) { logging_executor_class.new }
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              false
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness.configuration).to receive(:command_executor).and_return(logging_executor)
        allow(logging_executor).to receive(:which).with("test-cli").and_return(nil)
      end

      it "still runs host preflight checks" do
        expect(AgentHarness::Authentication).not_to receive(:auth_status)

        result = described_class.check(:test_provider)

        expect(result[:status]).to eq("error")
        expect(result[:message]).to include("not available")
        expect(result[:message]).to include("available? returned false")
        expect(result[:error_category]).to eq(:installation)
        expect(result[:check]).to eq(:availability)
      end
    end

    context "when the smoke test reports an authentication-specific adapter category" do
      let(:provider_class) do
        Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name
              :test_provider
            end

            def binary_name
              "test-cli"
            end

            def available?
              true
            end
          end

          def smoke_test(timeout: nil, provider_runtime: nil)
            {
              ok: false,
              status: "error",
              message: "Session expired",
              error_category: :auth_expired
            }
          end
        end
      end

      before do
        registry.register(:test_provider, provider_class)
        allow(AgentHarness::Authentication).to receive(:auth_status)
          .with(:test_provider)
          .and_return({valid: true, expires_at: nil, error: nil})
      end

      it "normalizes the failure to :authentication" do
        result = described_class.check(:test_provider)

        expect(result[:status]).to eq("error")
        expect(result[:error_category]).to eq(:authentication)
        expect(result[:check]).to eq(:smoke_test)
      end
    end

    context "when an unexpected error occurs" do
      before do
        allow(AgentHarness::Providers::Registry).to receive(:instance).and_raise(RuntimeError, "Unexpected failure")
      end

      it "returns error status with a sanitized message (class only, no raw details)" do
        result = described_class.check(:claude)

        expect(result[:status]).to eq("error")
        expect(result[:message]).to eq("Health check failed: RuntimeError")
        expect(result[:message]).not_to include("Unexpected failure")
      end

      it "logs only the exception class without the message" do
        require "logger"
        logger = instance_double(Logger, error: nil)
        allow(AgentHarness).to receive(:logger).and_return(logger)

        described_class.check(:claude)

        expect(logger).to have_received(:error).with("ProviderHealthCheck error for claude: RuntimeError")
      end
    end

    context "when a NotImplementedError occurs" do
      before do
        allow(AgentHarness::Providers::Registry).to receive(:instance)
          .and_raise(NotImplementedError, "provider must implement #health_status")
      end

      it "includes the exception message for easier diagnosis" do
        result = described_class.check(:claude)

        expect(result[:status]).to eq("error")
        expect(result[:message]).to eq("Health check failed: NotImplementedError: provider must implement #health_status")
      end
    end

    context "when a ConfigurationError occurs" do
      before do
        allow(AgentHarness::Providers::Registry).to receive(:instance)
          .and_raise(AgentHarness::ConfigurationError, "smoke_test_contract must define a non-empty :prompt")
      end

      it "includes the configuration failure details for easier diagnosis" do
        result = described_class.check(:claude)

        expect(result[:status]).to eq("error")
        expect(result[:message]).to eq(
          "Health check failed: AgentHarness::ConfigurationError: smoke_test_contract must define a non-empty :prompt"
        )
        expect(result[:error_category]).to eq(:configuration)
        expect(result[:check]).to eq(:provider_health)
      end
    end

    context "when the check exceeds the timeout" do
      before do
        allow(Timeout).to receive(:timeout).and_raise(Timeout::Error)
      end

      it "returns error status with timeout message" do
        result = described_class.check(:claude, timeout: 2)

        expect(result[:status]).to eq("error")
        expect(result[:message]).to include("timed out")
        # The outer timeout honors the provider contract timeout (30s)
        # when it exceeds the caller-supplied health-check timeout (2s).
        expect(result[:message]).to include("30s")
        expect(result[:error_category]).to eq(:timeout)
        expect(result[:check]).to eq(:timeout)
      end

      it "uses the caller timeout when the provider has no contract" do
        result = described_class.check(:nonexistent, timeout: 2)

        expect(result[:status]).to eq("error")
        expect(result[:message]).to include("timed out")
        expect(result[:message]).to include("2s")
        expect(result[:error_category]).to eq(:timeout)
      end
    end

    context "when timeout is nil or non-positive" do
      before do
        registry.register(:test_provider, Class.new(AgentHarness::Providers::Base) do
          class << self
            def provider_name = :test_provider
            def binary_name = "test-cli"
            def available? = false
          end
        end)
        allow_any_instance_of(AgentHarness::CommandExecutor).to receive(:which).with("test-cli").and_return(nil)
      end

      it "falls back to configured timeout when nil is passed" do
        result = described_class.check(:test_provider, timeout: nil)
        expect(result[:status]).to eq("error")
        expect(result[:message]).not_to include("timed out")
      end

      it "falls back to configured timeout when zero is passed" do
        result = described_class.check(:test_provider, timeout: 0)
        expect(result[:status]).to eq("error")
        expect(result[:message]).not_to include("timed out")
      end

      it "falls back to configured timeout when negative value is passed" do
        result = described_class.check(:test_provider, timeout: -1)
        expect(result[:status]).to eq("error")
        expect(result[:message]).not_to include("timed out")
      end
    end

    context "when provider_name is nil" do
      it "returns error status with a safe name" do
        result = described_class.check(nil)

        expect(result[:name]).to eq(:unknown)
        expect(result[:status]).to eq("error")
      end
    end
  end

  describe ".configured_timeout" do
    after do
      AgentHarness.reset!
    end

    it "honors a user-specified timeout from configuration" do
      AgentHarness.configure do |config|
        config.orchestration do |o|
          o.health_check do |h|
            h.timeout = 10
          end
        end
      end

      # Use a provider that will fail fast (unregistered) so we can inspect
      # the timeout value that gets embedded in a Timeout::Error message.
      allow(Timeout).to receive(:timeout).and_raise(Timeout::Error)

      result = described_class.check(:nonexistent)
      expect(result[:status]).to eq("error")
      expect(result[:message]).to include("10s")
    end
  end

  describe ".check_all" do
    let(:provider_class_a) do
      Class.new(AgentHarness::Providers::Base) do
        class << self
          def provider_name
            :provider_a
          end

          def binary_name
            "provider-a"
          end

          def available?
            true
          end
        end

        def smoke_test(timeout: nil, provider_runtime: nil)
          {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
        end
      end
    end

    let(:provider_class_b) do
      Class.new(AgentHarness::Providers::Base) do
        class << self
          def provider_name
            :provider_b
          end

          def binary_name
            "provider-b"
          end

          def available?
            false
          end
        end
      end
    end

    before do
      registry.register(:provider_a, provider_class_a)
      registry.register(:provider_b, provider_class_b)

      AgentHarness.configure do |config|
        config.provider(:provider_a) { |p| p.enabled = true }
        config.provider(:provider_b) { |p| p.enabled = true }
      end

      allow(AgentHarness::Authentication).to receive(:auth_status)
        .and_return({valid: false, expires_at: nil, error: "Not configured"})
      allow(AgentHarness::Authentication).to receive(:auth_status)
        .with(:provider_a)
        .and_return({valid: true, expires_at: nil, error: nil})
    end

    after do
      AgentHarness.reset!
    end

    it "returns results for all configured providers" do
      results = described_class.check_all

      names = results.map { |r| r[:name] }
      expect(names).to contain_exactly(:provider_a, :provider_b)
    end

    it "includes both passing and failing providers" do
      results = described_class.check_all

      ok_result = results.find { |r| r[:name] == :provider_a }
      error_result = results.find { |r| r[:name] == :provider_b }

      expect(ok_result[:status]).to eq("ok")
      expect(error_result[:status]).to eq("error")
    end

    it "accepts a timeout parameter" do
      results = described_class.check_all(timeout: 10)
      expect(results).to be_an(Array)
    end

    it "rejects a shared provider_runtime override" do
      expect {
        described_class.check_all(provider_runtime: {env: {"API_KEY" => "secret"}})
      }.to raise_error(ArgumentError, "provider_runtime is only supported for single-provider health checks")
    end

    it "skips disabled providers" do
      AgentHarness.configure do |config|
        config.provider(:provider_b) { |p| p.enabled = false }
      end

      results = described_class.check_all
      names = results.map { |r| r[:name] }
      expect(names).to contain_exactly(:provider_a)
    end

    it "returns empty results when all configured providers are disabled" do
      AgentHarness.configure do |config|
        config.provider(:provider_a) { |p| p.enabled = false }
        config.provider(:provider_b) { |p| p.enabled = false }
      end

      results = described_class.check_all
      expect(results).to be_empty
    end

    it "falls back to all registered providers when none are configured" do
      AgentHarness.reset!
      results = described_class.check_all

      names = results.map { |r| r[:name] }
      expect(names).to include(:provider_a, :provider_b)
    end
  end

  describe ".format_results" do
    it "formats successful results with checkmarks" do
      results = [
        {name: :openai, status: "ok", message: "Authenticated successfully", latency_ms: 120}
      ]

      output = described_class.format_results(results)

      expect(output).to include("✓")
      expect(output).to include("openai")
      expect(output).to include("OK")
      expect(output).to include("120ms")
      expect(output).to include("All 1 provider healthy.")
    end

    it "formats failed results with X marks" do
      results = [
        {name: :anthropic, status: "error", message: "Invalid API key", latency_ms: 50}
      ]

      output = described_class.format_results(results)

      expect(output).to include("✗")
      expect(output).to include("anthropic")
      expect(output).to include("Invalid API key")
      expect(output).to include("1 failed")
    end

    it "formats degraded results with tilde markers" do
      results = [
        {name: :gemini, status: "degraded", message: "Endpoint unreachable", latency_ms: 200}
      ]

      output = described_class.format_results(results)

      expect(output).to include("~")
      expect(output).to include("gemini")
      expect(output).to include("Endpoint unreachable")
      expect(output).to include("1 degraded")
    end

    it "formats mixed results correctly" do
      results = [
        {name: :openai, status: "ok", message: "Authenticated successfully", latency_ms: 120},
        {name: :anthropic, status: "error", message: "Invalid API key", latency_ms: nil},
        {name: :gemini, status: "degraded", message: "Endpoint unreachable", latency_ms: 50}
      ]

      output = described_class.format_results(results)

      expect(output).to include("Checking providers...")
      expect(output).to include("✓")
      expect(output).to include("✗")
      expect(output).to include("~")
      expect(output).to include("1 failed")
      expect(output).to include("1 degraded")
    end

    it "uses singular 'provider' when only one result" do
      results = [
        {name: :openai, status: "error", message: "Failed", latency_ms: 50}
      ]

      output = described_class.format_results(results)

      expect(output).to include("1 provider checked")
      expect(output).not_to include("providers checked")
    end

    it "uses plural 'providers' when multiple results" do
      results = [
        {name: :openai, status: "ok", message: "OK", latency_ms: 50},
        {name: :claude, status: "ok", message: "OK", latency_ms: 50}
      ]

      output = described_class.format_results(results)

      expect(output).to include("All 2 providers healthy.")
    end

    it "handles empty results with explicit message" do
      output = described_class.format_results([])

      expect(output).to include("Checking providers...")
      expect(output).to include("No providers checked.")
      expect(output).not_to include("All 0")
    end

    it "handles nil latency for ok results" do
      results = [
        {name: :test, status: "ok", message: "OK", latency_ms: nil}
      ]

      output = described_class.format_results(results)
      expect(output).to include("✓")
      expect(output).not_to include("ms")
    end
  end

  describe "integration with AgentHarness module" do
    let(:provider_class) do
      Class.new(AgentHarness::Providers::Base) do
        class << self
          def provider_name
            :test_provider
          end

          def binary_name
            "test-cli"
          end

          def available?
            true
          end

          def smoke_test_contract
            AgentHarness::Providers::Base::DEFAULT_SMOKE_TEST_CONTRACT
          end
        end

        def smoke_test(timeout: nil, provider_runtime: nil)
          {ok: true, status: "ok", message: "Smoke test passed", error_category: nil}
        end
      end
    end

    before do
      registry.register(:test_provider, provider_class)

      AgentHarness.configure do |config|
        config.provider(:test_provider) { |p| p.enabled = true }
      end

      allow(AgentHarness::Authentication).to receive(:auth_status)
        .and_return({valid: false, expires_at: nil, error: "Not configured"})
      allow(AgentHarness::Authentication).to receive(:auth_status)
        .with(:test_provider)
        .and_return({valid: true, expires_at: nil, error: nil})
    end

    after do
      AgentHarness.reset!
    end

    it "exposes check_providers on the module" do
      results = AgentHarness.check_providers
      expect(results).to be_an(Array)
      test_result = results.find { |r| r[:name] == :test_provider }
      expect(test_result[:status]).to eq("ok")
      expect(test_result[:message]).to eq(
        "Registered, authenticated, and smoke test passed (health/config checks use defaults)"
      )
    end

    it "exposes check_provider on the module" do
      result = AgentHarness.check_provider(:test_provider)
      expect(result[:name]).to eq(:test_provider)
      expect(result[:status]).to eq("ok")
      expect(result[:message]).to eq(
        "Registered, authenticated, and smoke test passed (health/config checks use defaults)"
      )
    end

    it "rejects provider_runtime on check_providers" do
      expect {
        AgentHarness.check_providers(provider_runtime: {env: {"API_KEY" => "secret"}})
      }.to raise_error(ArgumentError, "provider_runtime is only supported for single-provider health checks")
    end

    it "exposes smoke_test_contract on the module" do
      contract = AgentHarness.smoke_test_contract(:test_provider)

      expect(contract).to include(prompt: "Reply with exactly OK.")
    end

    it "exposes provider_smoke_test_contract wrapper on the module" do
      contract = AgentHarness.provider_smoke_test_contract(:test_provider)

      expect(contract).to include(prompt: "Reply with exactly OK.")
    end
  end
end
