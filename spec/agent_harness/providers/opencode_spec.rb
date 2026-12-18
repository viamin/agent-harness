# frozen_string_literal: true

RSpec.describe AgentHarness::Providers::Opencode do
  describe ".provider_name" do
    it "returns :opencode" do
      expect(described_class.provider_name).to eq(:opencode)
    end
  end

  describe ".binary_name" do
    it "returns opencode" do
      expect(described_class.binary_name).to eq("opencode")
    end
  end

  describe ".installation_contract" do
    it "exposes OpenCode CLI install metadata" do
      contract = described_class.installation_contract

      expect(contract).to include(
        source: :npm,
        package_name: "opencode-ai",
        version: "1.19.6",
        binary_name: "opencode"
      )
      expect(contract[:package]).to eq("opencode-ai@1.19.6")
      expect(contract[:supported_versions]).to eq(["1.19.6"])
      expect(contract[:version_requirement]).to eq([">= 1.19.6", "< 2.0.0"])
      expect(contract[:install_command]).to eq(
        ["npm", "install", "-g", "--ignore-scripts", "opencode-ai@1.19.6"]
      )
    end

    it "declares requires_postinstall as true" do
      contract = described_class.installation_contract

      expect(contract[:requires_postinstall]).to be true
    end

    it "exposes a postinstall_command for the trusted native binary download" do
      contract = described_class.installation_contract

      expect(contract[:postinstall_command]).to include("raw_arch=$(uname -m)")
      expect(contract[:postinstall_command]).to include("target_arch=arm64")
      expect(contract[:postinstall_command]).to include("target_arch=x64")
      expect(contract[:postinstall_command]).to include("postinstall.mjs")
      expect(contract[:postinstall_command]).to include("\"$binary_path\" --version >/dev/null")
    end

    it "keeps the runtime binary aligned with the install contract" do
      contract = described_class.installation_contract

      expect(contract[:binary_name]).to eq(described_class.binary_name)
    end

    it "supports explicit versions within the advertised requirement" do
      contract = described_class.installation_contract(version: "1.19.6")

      expect(contract[:version]).to eq("1.19.6")
      expect(contract[:install_command]).to eq(
        ["npm", "install", "-g", "--ignore-scripts", "opencode-ai@1.19.6"]
      )
    end

    it "preserves postinstall fields in versioned contracts" do
      contract = described_class.installation_contract(version: "1.19.6")

      expect(contract[:requires_postinstall]).to be true
      expect(contract[:postinstall_command]).to include("raw_arch=$(uname -m)")
      expect(contract[:postinstall_command]).to include("\"$binary_path\" --version >/dev/null")
    end

    it "reuses the default frozen install contract" do
      expect(described_class.installation_contract).to equal(described_class.installation_contract)
    end

    it "reuses the default frozen install contract for explicit default versions" do
      default_contract = described_class.installation_contract

      expect(described_class.installation_contract(version: "1.19.6")).to equal(default_contract)
      expect(described_class.installation_contract(version: " 1.19.6 ")).to equal(default_contract)
    end

    it "normalizes surrounding whitespace in supported explicit versions" do
      contract = described_class.installation_contract(version: " 1.19.6 ")

      expect(contract[:version]).to eq("1.19.6")
      expect(contract[:package]).to eq("opencode-ai@1.19.6")
      expect(contract[:install_command]).to eq(
        ["npm", "install", "-g", "--ignore-scripts", "opencode-ai@1.19.6"]
      )
    end

    it "rejects versions outside the advertised requirement" do
      expect {
        described_class.installation_contract(version: "2.0.0")
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version/)
    end

    it "rejects malformed versions with the provider-specific error" do
      expect {
        described_class.installation_contract(version: "not-a-version")
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version "not-a-version"/)
    end

    it "rejects nil versions with the provider-specific error" do
      expect {
        described_class.installation_contract(version: nil)
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version nil/)
    end

    it "rejects blank versions with the provider-specific error" do
      expect {
        described_class.installation_contract(version: "")
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version ""/)
    end

    it "rejects whitespace-only versions with the provider-specific error" do
      expect {
        described_class.installation_contract(version: "   ")
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version "   "/)
    end

    it "rejects non-string versions with the provider-specific error" do
      expect {
        described_class.installation_contract(version: 1.3)
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version 1\.3/)
    end

    it "deep-freezes nested contract values" do
      contract = described_class.installation_contract

      expect(contract).to be_frozen
      expect(contract[:package]).to be_frozen
      expect(contract[:package_name]).to be_frozen
      expect(contract[:version]).to be_frozen
      expect(contract[:binary_name]).to be_frozen
      expect(contract[:postinstall_command]).to be_frozen
      expect { contract[:install_command_prefix] << "opencode-ai" }.to raise_error(FrozenError)
      expect { contract[:install_command] << "opencode-ai" }.to raise_error(FrozenError)
      expect { contract[:supported_versions] << "1.18.17" }.to raise_error(FrozenError)
      expect { contract[:version_requirement] << ">= 1.18.17" }.to raise_error(FrozenError)
    end
  end

  describe ".install_command" do
    it "builds the default install command from the contract" do
      expect(described_class.install_command).to eq(
        ["npm", "install", "-g", "--ignore-scripts", "opencode-ai@1.19.6"]
      )
    end

    it "supports explicit version overrides" do
      expect(described_class.install_command(version: "1.19.6")).to eq(
        ["npm", "install", "-g", "--ignore-scripts", "opencode-ai@1.19.6"]
      )
    end

    it "reuses the default frozen install command for explicit default versions" do
      default_install_command = described_class.install_command

      expect(described_class.install_command(version: "1.19.6")).to equal(default_install_command)
      expect(described_class.install_command(version: " 1.19.6 ")).to equal(default_install_command)
    end

    it "normalizes surrounding whitespace in explicit version overrides" do
      expect(described_class.install_command(version: " 1.19.6 ")).to eq(
        ["npm", "install", "-g", "--ignore-scripts", "opencode-ai@1.19.6"]
      )
    end

    it "rejects unsupported version overrides" do
      expect {
        described_class.install_command(version: "1.18.17")
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version/)
    end

    it "rejects malformed version overrides with the provider-specific error" do
      expect {
        described_class.install_command(version: "not-a-version")
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version "not-a-version"/)
    end

    it "rejects nil version overrides with the provider-specific error" do
      expect {
        described_class.install_command(version: nil)
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version nil/)
    end

    it "rejects blank version overrides with the provider-specific error" do
      expect {
        described_class.install_command(version: "")
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version ""/)
    end

    it "rejects whitespace-only version overrides with the provider-specific error" do
      expect {
        described_class.install_command(version: "   ")
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version "   "/)
    end

    it "rejects non-string version overrides with the provider-specific error" do
      expect {
        described_class.install_command(version: 1.3)
      }.to raise_error(ArgumentError, /Unsupported OpenCode CLI version 1\.3/)
    end
  end

  describe ".firewall_requirements" do
    it "returns required domains" do
      requirements = described_class.firewall_requirements
      expect(requirements[:domains]).to include("api.openai.com")
    end
  end

  describe ".instruction_file_paths" do
    it "returns empty array" do
      expect(described_class.instruction_file_paths).to eq([])
    end
  end

  describe ".discover_models" do
    it "returns empty when not available" do
      allow(described_class).to receive(:available?).and_return(false)
      expect(described_class.discover_models).to eq([])
    end
  end

  describe "instance" do
    let(:mock_executor) do
      instance_double(AgentHarness::CommandExecutor)
    end

    subject(:provider) { described_class.new(executor: mock_executor) }

    describe "#name" do
      it "returns opencode" do
        expect(provider.name).to eq("opencode")
      end
    end

    describe "#display_name" do
      it "returns OpenCode CLI" do
        expect(provider.display_name).to eq("OpenCode CLI")
      end
    end

    describe "#configuration_schema" do
      it "has no configurable fields" do
        schema = provider.configuration_schema
        expect(schema[:fields]).to eq([])
      end

      it "reports openai_compatible as true" do
        expect(provider.configuration_schema[:openai_compatible]).to be true
      end

      it "uses api_key auth mode" do
        expect(provider.configuration_schema[:auth_modes]).to eq([:api_key])
      end
    end

    describe "#capabilities" do
      it "returns minimal capabilities" do
        caps = provider.capabilities
        expect(caps[:streaming]).to be false
        expect(caps[:mcp]).to be false
        expect(caps[:privacy_routing]).to eq(
          provider: "openrouter",
          policies: {zdr: [true], data_collection: ["deny"]}
        )
      end
    end

    describe "#preflight_check" do
      let(:transport) { instance_double(AgentHarness::Api::ChatTransport) }
      let(:provider) { described_class.new(executor: mock_executor, preflight_transport: transport) }
      let(:runtime) do
        AgentHarness::ProviderRuntime.new(
          model: "MiniMax-M3",
          base_url: "https://api.minimax.example/anthropic",
          api_provider: "minimax",
          env: {"MINIMAX_API_KEY" => "secret"}
        )
      end

      before do
        allow(transport).to receive(:call)
      end

      it "surfaces a MiniMax HTTP 429 as a structured Token Plan rate limit" do
        allow(transport).to receive(:call).and_return(
          status: :failed,
          error: {category: :transient, code: :rate_limited, retryable: true}
        )

        result = provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

        expect(result).to eq(
          healthy: false,
          preflight: :performed,
          reason: "MiniMax Token Plan rate limit reached",
          error_category: :rate_limited,
          diagnostics: {
            category: :transient,
            code: :rate_limited,
            status: :failed,
            retryable: true,
            operation: :chat,
            stage: :provider_request
          }
        )
        expect(transport).to have_received(:call).with(hash_including(
          timeout: {read_seconds: 5},
          retry: {max_attempts: 1},
          candidates: [hash_including(
            provider: :anthropic,
            protocol: :messages,
            model: "MiniMax-M3",
            endpoint: "https://api.minimax.example/anthropic"
          )]
        ))
      end

      it "includes a reset time only when MiniMax supplies Retry-After" do
        allow(transport).to receive(:call).and_return(
          status: :failed,
          error: {
            category: :transient,
            code: :rate_limited,
            retryable: true,
            retry_after_seconds: 30
          }
        )

        before = Time.now.utc + 30
        result = provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

        expect(result[:reset_at]).to be_between(before, Time.now.utc + 30)
      end

      it "preserves an HTTP-date Retry-After through the MiniMax preflight" do
        adapter = AgentHarness::Api::RubyLlmChatAdapter.new
        live_transport = AgentHarness::Api::ChatTransport.new(adapter: adapter)
        live_provider = described_class.new(executor: mock_executor, preflight_transport: live_transport)
        reset_at = Time.now.utc + 120
        response = Faraday::Response.new(
          status: 429,
          response_headers: {"Retry-After" => reset_at.httpdate}
        )
        allow(adapter).to receive(:call).and_raise(
          RubyLLM::RateLimitError.new("rate limited", response: response)
        )

        result = live_provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

        expect(result).to include(healthy: false, error_category: :rate_limited)
        expect(result[:reset_at]).to be_within(0.1).of(Time.httpdate(reset_at.httpdate))
      end

      it "omits an oversized finite Retry-After header and derived reset time" do
        adapter = AgentHarness::Api::RubyLlmChatAdapter.new
        live_transport = AgentHarness::Api::ChatTransport.new(adapter: adapter)
        live_provider = described_class.new(executor: mock_executor, preflight_transport: live_transport)
        response = Faraday::Response.new(status: 429, response_headers: {"Retry-After" => "1e308"})
        allow(adapter).to receive(:call).and_raise(
          RubyLLM::RateLimitError.new("rate limited", response: response)
        )

        result = live_provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

        expect(result[:diagnostics]).not_to have_key(:retry_after_seconds)
        expect(result).not_to have_key(:reset_at)
      end

      it "keeps successful agent text mentioning a limit healthy" do
        allow(transport).to receive(:call).and_return(
          status: :succeeded,
          content: "Token Plan usage limit reached"
        )

        result = provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

        expect(result).to eq(
          healthy: true,
          preflight: :performed,
          diagnostics: {
            category: :success, code: :provider_check_succeeded, status: :succeeded,
            retryable: false, operation: :chat, stage: :provider_request
          }
        )
      end

      it "does not classify unrelated transport failures as rate limits" do
        allow(transport).to receive(:call).and_return(
          status: :failed,
          error: {category: :transient, code: :connection_failed, retryable: true}
        )

        result = provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

        expect(result).to eq(
          healthy: false,
          preflight: :performed,
          reason: "MiniMax preflight request failed",
          error_category: :transient,
          diagnostics: {
            category: :transient,
            code: :connection_failed,
            status: :failed,
            retryable: true,
            operation: :chat,
            stage: :provider_request
          }
        )
      end

      [
        [{category: :authentication, code: :invalid_credential, retryable: false, http_status: 401},
          {category: :authentication, code: :invalid_credential, status: :failed, http_status: 401, retryable: false,
           operation: :chat, stage: :provider_request}],
        [{category: :configuration, code: :invalid_configuration, retryable: false, http_status: 404},
          {category: :configuration, code: :invalid_configuration, status: :failed, http_status: 404, retryable: false,
           operation: :chat, stage: :provider_request}],
        [{category: :context_length, code: :context_length_exceeded, retryable: false},
          {category: :context_length, code: :context_length_exceeded, status: :failed, retryable: false,
           operation: :chat, stage: :provider_request}],
        [{category: :transient, code: :timeout, retryable: true},
          {category: :transient, code: :timeout, status: :failed, retryable: true,
           operation: :chat, stage: :provider_request}],
        [{category: :transient, code: :service_unavailable, retryable: true, http_status: 503},
          {category: :transient, code: :service_unavailable, status: :failed, http_status: 503, retryable: true,
           operation: :chat, stage: :provider_request}]
      ].each do |error, diagnostics|
        it "retains allowlisted #{error[:code]} preflight diagnostics" do
          allow(transport).to receive(:call).and_return(status: :failed, error: error)

          result = provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

          expect(result).to include(healthy: false, error_category: error[:category], diagnostics: diagnostics)
        end
      end

      it "retains safe rate-limit diagnostics and the existing reset contract" do
        allow(transport).to receive(:call).and_return(
          status: :failed,
          error: {category: :transient, code: :rate_limited, retryable: true, http_status: 429,
                  retry_after_seconds: 30}
        )

        result = provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

        expect(result[:diagnostics]).to eq(
          category: :transient, code: :rate_limited, status: :failed, http_status: 429, retryable: true,
          retry_after_seconds: 30.0, operation: :chat, stage: :provider_request
        )
        expect(result[:reset_at]).to be_within(0.1).of(Time.now.utc + 30)
      end

      it "drops raw and unrecognized provider diagnostics" do
        secret = "minimax-secret-value"
        allow(transport).to receive(:call).and_return(
          status: :failed,
          error: {category: secret, code: secret, retryable: secret, http_status: "401 #{secret}",
                  retry_after_seconds: "30 #{secret}", message: secret,
                  endpoint: "https://#{secret}@api.example", response: {body: secret}, api_key: secret}
        )

        result = provider.preflight_check(env: runtime.env, timeout: 5, provider_runtime: runtime)

        expect(result[:diagnostics]).to eq(category: :unknown, code: :unclassified_provider_error,
          status: :failed, operation: :chat, stage: :provider_request)
        expect(result.to_s).not_to include(secret)
      end

      it "identifies unavailable endpoint and model diagnostics as request validation failures" do
        missing_endpoint = AgentHarness::ProviderRuntime.new(
          model: "MiniMax-M3", api_provider: "minimax", env: {"MINIMAX_API_KEY" => "secret"}
        )
        missing_model = AgentHarness::ProviderRuntime.new(
          base_url: "https://api.minimax.example", api_provider: "minimax",
          env: {"MINIMAX_API_KEY" => "secret"}
        )

        results = [missing_endpoint, missing_model].map do |invalid_runtime|
          provider.preflight_check(env: invalid_runtime.env, timeout: 5, provider_runtime: invalid_runtime)
        end

        expect(results.map { |result| result[:reason] }).to eq([
          "MiniMax preflight requires an API endpoint",
          "MiniMax preflight requires a model"
        ])
        expect(results).to all(include(
          healthy: false,
          error_category: :configuration,
          diagnostics: {
            category: :configuration,
            code: :invalid_configuration,
            status: :failed,
            retryable: false,
            operation: :chat,
            stage: :request_validation
          }
        ))
        expect(transport).not_to have_received(:call)
      end

      it "reports an explicitly skipped preflight for unsupported runtimes" do
        other_runtime = AgentHarness::ProviderRuntime.new(api_provider: "openrouter")

        result = provider.preflight_check(env: {}, timeout: 5, provider_runtime: other_runtime)

        expect(result).to eq(
          healthy: true,
          preflight: :skipped,
          diagnostics: {
            category: :skipped, code: :unsupported_runtime, status: :skipped,
            retryable: false, operation: :chat, stage: :provider_selection
          }
        )
        expect(transport).not_to have_received(:call)
      end

      %w[zai zai-coding-plan zhipuai zhipuai-coding-plan].each do |api_provider|
        it "probes the #{api_provider} GLM runtime with its effective request settings" do
          glm_runtime = AgentHarness::ProviderRuntime.new(
            model: "#{api_provider}/glm-5.3",
            base_url: "https://configured.example/api/v4",
            api_provider: api_provider,
            env: {"ZHIPU_API_KEY" => "runtime-secret"},
            chat_base_url: "https://effective.example/api/v4",
            chat_model: "#{api_provider}/glm-5.3-highspeed",
            chat_api_key: "effective-secret"
          )
          allow(transport).to receive(:call).and_return(status: :succeeded, content: "OK")

          result = provider.preflight_check(env: glm_runtime.env, timeout: 3, provider_runtime: glm_runtime)

          expect(result).to include(healthy: true, preflight: :performed)
          expect(result[:diagnostics]).to include(
            category: :success, code: :provider_check_succeeded, status: :succeeded,
            operation: :chat, stage: :provider_request
          )
          expect(transport).to have_received(:call).with(hash_including(
            timeout: {read_seconds: 3},
            retry: {max_attempts: 1},
            candidates: [{
              provider: :openai,
              protocol: :chat_completions,
              authentication_mode: :api_key,
              model: "glm-5.3-highspeed",
              endpoint: "https://effective.example/api/v4",
              credentials: {api_key: "effective-secret"}
            }]
          ))
        end
      end

      [
        [{category: :authentication, code: :invalid_credential, http_status: 401, retryable: false},
          :authentication, :invalid_credential, false],
        [{category: :billing, code: :billing_unavailable, http_status: 402, retryable: false},
          :billing, :billing_unavailable, false],
        [{category: :transient, code: :rate_limited, http_status: 429, retryable: true,
          retry_after_seconds: 20}, :transient, :rate_limited, true],
        [{category: :transient, code: :server_error, http_status: 500, retryable: true},
          :transient, :server_error, true],
        [{category: :transient, code: :timeout, retryable: true},
          :transient, :timeout, true]
      ].each do |error, category, code, retryable|
        it "exposes bounded GLM #{code} diagnostics without changing its failure class" do
          glm_runtime = AgentHarness::ProviderRuntime.new(
            model: "zai-coding-plan/glm-5.3",
            base_url: "https://api.z.ai/api/coding/paas/v4",
            api_provider: "zai-coding-plan",
            env: {"ZAI_API_KEY" => "secret"}
          )
          allow(transport).to receive(:call).and_return(status: :failed, error: error)

          result = provider.preflight_check(env: glm_runtime.env, timeout: 4, provider_runtime: glm_runtime)

          expect(result).to include(
            healthy: false, preflight: :performed, reason: "GLM preflight request failed",
            error_category: category
          )
          expect(result[:diagnostics]).to include(
            category: category, code: code, status: :failed, retryable: retryable,
            operation: :chat, stage: :provider_request
          )
          expected_limit = if code == :rate_limited
            :subscription
          elsif code == :billing_unavailable
            :metered_credits
          end
          expect(result[:diagnostics][:limit_type]).to eq(expected_limit) if expected_limit
        end
      end

      it "sanitizes credential-bearing GLM transport details" do
        secret = "glm-secret-value"
        glm_runtime = AgentHarness::ProviderRuntime.new(
          model: "zai/glm-5.3", base_url: "https://api.z.ai/api/paas/v4",
          api_provider: "zai", env: {"ZAI_API_KEY" => secret}
        )
        allow(transport).to receive(:call).and_return(
          status: :failed,
          error: {category: secret, code: secret, message: secret, api_key: secret,
                  headers: {authorization: secret}, endpoint: "https://#{secret}@example.test"}
        )

        result = provider.preflight_check(env: glm_runtime.env, timeout: 4, provider_runtime: glm_runtime)

        expect(result[:diagnostics]).to eq(
          category: :unknown, code: :unclassified_provider_error, status: :failed,
          operation: :chat, stage: :provider_request
        )
        expect(result.to_s).not_to include(secret)
      end
    end

    describe "#smoke_test" do
      it "reports a bounded CLI execution timeout without exposing exception text" do
        secret = "cli-secret-value"
        allow(mock_executor).to receive(:execute)
          .and_raise(AgentHarness::TimeoutError, "timed out near #{secret}")

        result = provider.smoke_test(timeout: 2, provider_runtime: {
          model: "zai-coding-plan/glm-5.3", api_provider: "zai-coding-plan"
        })

        expect(result[:diagnostics]).to eq(
          category: :timeout, code: :timeout, status: :failed, retryable: true,
          operation: :cli_smoke, stage: :cli_execution, output_received: false
        )
        expect(result.to_s).not_to include(secret)
      end

      [
        ["authentication failed", :authentication, :invalid_credential, false],
        ["rate limit exceeded", :transient, :rate_limited, true],
        ["quota exceeded", :billing, :billing_unavailable, false]
      ].each do |error, category, code, retryable|
        it "normalizes #{code} CLI failures into public diagnostics" do
          allow(mock_executor).to receive(:execute).and_return(
            AgentHarness::CommandExecutor::Result.new(
              stdout: "", stderr: error, exit_code: 1, duration: 0.1
            )
          )

          result = provider.smoke_test(timeout: 2, provider_runtime: {
            model: "zai-coding-plan/glm-5.3", api_provider: "zai-coding-plan"
          })

          expect(result[:diagnostics]).to eq(
            category: category, code: code, status: :failed, retryable: retryable,
            operation: :cli_smoke, stage: :cli_execution, output_received: false
          )
        end
      end
    end

    describe "#send_message" do
      def prepared_config(provider, runtime)
        plan = provider.plan_execution(prompt: "Hello", provider_runtime: runtime)
        JSON.parse(plan.fetch(:preparation).file_writes.fetch(0).content)
      end

      it "materializes the ProviderRuntime privacy contract into OpenRouter's request body options" do
        payload = prepared_config(provider, {
          model: "openrouter/anthropic/claude-3.5-sonnet",
          api_provider: "openrouter",
          privacy_routing: {zdr: true, data_collection: "deny"}
        })

        expect(payload.dig("provider", "openrouter", "options", "extraBody", "provider")).to eq(
          "zdr" => true,
          "data_collection" => "deny"
        )
      end

      it "translates the downstream legacy provider entry into consumed OpenRouter options" do
        payload = prepared_config(provider, {
          model: "openrouter/anthropic/claude-3.5-sonnet",
          api_provider: "openrouter",
          metadata: {config: {provider: {openrouter: {zdr: true, data_collection: "deny"}}}}
        })

        openrouter = payload.dig("provider", "openrouter")
        expect(openrouter).not_to include("zdr", "data_collection")
        expect(openrouter.dig("options", "extraBody", "provider")).to eq(
          "zdr" => true,
          "data_collection" => "deny"
        )
      end

      it "preserves privacy routing when the runtime model changes" do
        privacy = {zdr: true, data_collection: "deny"}
        models = %w[openrouter/anthropic/claude-3.5-sonnet openrouter/openai/gpt-5]

        routes = models.map do |model|
          prepared_config(provider, {
            model: model,
            api_provider: "openrouter",
            privacy_routing: privacy
          }).dig("provider", "openrouter", "options", "extraBody", "provider")
        end

        expect(routes).to all(eq("zdr" => true, "data_collection" => "deny"))
      end

      it "rejects privacy routing on a non-OpenRouter route before execution" do
        allow(mock_executor).to receive(:execute)

        expect {
          provider.send_message(
            prompt: "secret prompt",
            provider_runtime: {
              model: "openai/gpt-5",
              api_provider: "openai",
              env: {"OPENAI_API_KEY" => "do-not-log"},
              privacy_routing: {zdr: true, data_collection: "deny"}
            }
          )
        }.to raise_error(AgentHarness::ConfigurationError, /only supported for OpenRouter/)

        expect(mock_executor).not_to have_received(:execute)
      end

      it "rejects unsupported OpenRouter privacy policies before execution without exposing values" do
        allow(mock_executor).to receive(:execute)

        expect {
          provider.send_message(
            prompt: "secret prompt",
            provider_runtime: {
              model: "openrouter/openai/gpt-5",
              api_provider: "openrouter",
              env: {"OPENROUTER_API_KEY" => "do-not-log"},
              privacy_routing: {zdr: false, data_collection: "allow"}
            }
          )
        }.to raise_error(AgentHarness::ConfigurationError) { |error|
          expect(error.message).to eq("Unsupported OpenCode OpenRouter privacy routing policy")
          expect(error.message).not_to include("do-not-log", "secret prompt", "allow")
        }

        expect(mock_executor).not_to have_received(:execute)
      end

      it "leaves ordinary non-ZDR routes unchanged" do
        payload = prepared_config(provider, {
          model: "openrouter/openai/gpt-5",
          api_provider: "openrouter",
          metadata: {config: {provider: {openrouter: {options: {timeout: 30_000}}}}}
        })

        expect(payload.dig("provider", "openrouter")).to eq("options" => {"timeout" => 30_000})
      end

      it "uses a tool-free native agent and explicit title for text requests" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(stdout: "response", stderr: "", exit_code: 0, duration: 1.0)
        )
        runtime = AgentHarness::ProviderRuntime.new(
          model: "zai-coding-plan/glm-5.3",
          metadata: {config: {provider: {"zai-coding-plan" => {models: {"glm-5.3" => {}}}}}}
        )

        provider.send_message(prompt: "Assess the supplied evidence", mode: :text, tools: :none, provider_runtime: runtime)

        expect(provider.supports_tool_control?).to be true
        expect(mock_executor).to have_received(:execute) do |command, **options|
          agent_name = command.fetch(command.index("--agent") + 1)
          expect(agent_name).to match(/\Aagent-harness-text-[0-9a-f]{32}\z/)
          expect(command).to include("--title", "Agent Harness text request")
          payload = JSON.parse(options.fetch(:preparation).file_writes.first.content)
          expect(payload.fetch("permission")).to eq("*" => "deny")
          expect(payload.dig("agent", agent_name, "permission")).to eq("*" => "deny")
          expect(payload.dig("agent", agent_name, "tools")).to eq("*" => false)
          expect(payload.dig("provider", "zai-coding-plan", "models")).to have_key("glm-5.3")
        end
        expect(runtime.metadata.dig(:config, :agent)).to be_nil
      end

      it "rejects conflicting text-agent flags before executing" do
        allow(mock_executor).to receive(:execute)
        runtime = AgentHarness::ProviderRuntime.new(flags: ["--agent=custom-private-agent"])

        expect {
          provider.send_message(prompt: "Private input", tools: :none, provider_runtime: runtime)
        }.to raise_error(AgentHarness::ConfigurationError, "OpenCode tools: :none requires a fresh local text session without command or session overrides")
        expect(mock_executor).not_to have_received(:execute)
      end

      ["--attach=http://127.0.0.1:4096", "--command=build", "--session=old", "--continue", "--fork", "--"].each do |flag|
        it "rejects #{flag} rather than bypassing the local text agent" do
          expect {
            provider.plan_execution(prompt: "Private input", tools: :none, provider_runtime: {flags: [flag]})
          }.to raise_error(AgentHarness::ConfigurationError)
        end
      end

      it "treats a flag-shaped prompt as literal text" do
        plan = provider.plan_execution(prompt: "--agent=build", tools: :none)

        expect(plan.fetch(:command)).not_to include("--agent=build")
        expect(plan.fetch(:stdin_data)).to eq("--agent=build")
      end

      it "warns when a tool allow-list cannot be enforced" do
        logger = instance_double(Logger, debug: nil, warn: nil)
        provider = described_class.new(logger: logger, executor: mock_executor)
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(stdout: "response", stderr: "", exit_code: 0, duration: 1.0)
        )

        provider.send_message(prompt: "Hello", tools: [:read_file])

        expect(logger).to have_received(:warn).with(
          "[AgentHarness::opencode] tools option is not supported by this provider and will be ignored"
        )
      end

      it "materializes a text-only config without a runtime override" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(stdout: "response", stderr: "", exit_code: 0, duration: 1.0)
        )

        provider.send_message(prompt: "Hello", tools: :none)

        expect(mock_executor).to have_received(:execute) do |_, **options|
          payload = JSON.parse(options.fetch(:preparation).file_writes.first.content)
          expect(payload.fetch("permission")).to eq("*" => "deny")
        end
      end

      it "executes opencode run with the prompt" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["opencode", "run"],
          hash_including(stdin_data: "Hello")
        )

        provider.send_message(prompt: "Hello")
      end

      it "raises a typed actionable error when the executor cannot accept stdin" do
        unsupported_executor = Class.new do
          def execute(_command, timeout: nil, env: {}, preparation: nil)
          end
        end.new
        unsupported_provider = described_class.new(executor: unsupported_executor)

        expect { unsupported_provider.send_message(prompt: "secret prompt") }
          .to raise_error(AgentHarness::UnsupportedInputTransportError) { |error|
            expect(error.provider).to eq(:opencode)
            expect(error.transport).to eq(:stdin)
            expect(error.message).to include("stdin_data:")
            expect(error.message).not_to include("secret prompt")
          }
      end

      it "uses the install contract binary in the runtime command" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        binary = "opencode-custom"
        contract = described_class.installation_contract.merge(binary_name: binary).freeze
        allow(described_class).to receive(:installation_contract).and_return(contract)

        expect(mock_executor).to receive(:execute).with(
          [binary, "run"],
          hash_including(stdin_data: "Hello")
        )

        provider.send_message(prompt: "Hello")
      end

      it "preserves a MiniMax provider map while applying the runtime model" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute) do |_command, options|
          write = options.fetch(:preparation).file_writes.fetch(0)
          payload = JSON.parse(write.content)

          expect(payload.fetch("model")).to eq("minimax/MiniMax-M2.1")
          expect(payload.fetch("baseURL")).to eq("https://api.minimax.io/anthropic")
          expect(payload.fetch("theme")).to eq("system")
          expect(payload.fetch("provider")).to eq(
            "minimax" => {
              "npm" => "@ai-sdk/anthropic",
              "options" => {"baseURL" => "https://api.minimax.io/anthropic"},
              "models" => {"MiniMax-M2.1" => {"name" => "MiniMax M2.1"}}
            }
          )
          AgentHarness::CommandExecutor::Result.new(stdout: "response", stderr: "", exit_code: 0, duration: 1.0)
        end

        provider.send_message(
          prompt: "Hello",
          provider_runtime: {
            model: "minimax/MiniMax-M2.1",
            api_provider: "minimax",
            base_url: "https://api.minimax.io/anthropic",
            metadata: {
              config: {
                theme: "system",
                provider: {
                  minimax: {
                    npm: "@ai-sdk/anthropic",
                    options: {baseURL: "https://api.minimax.io/anthropic"},
                    models: {"MiniMax-M2.1" => {name: "MiniMax M2.1"}}
                  }
                }
              }
            }
          }
        )
      end

      it "does not serialize api_provider when metadata config is absent" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(stdout: "response", stderr: "", exit_code: 0, duration: 1.0)
        )

        expect(mock_executor).to receive(:execute) do |_command, options|
          payload = JSON.parse(options.fetch(:preparation).file_writes.fetch(0).content)

          expect(payload).not_to have_key("provider")
          AgentHarness::CommandExecutor::Result.new(stdout: "response", stderr: "", exit_code: 0, duration: 1.0)
        end

        provider.send_message(prompt: "Hello", provider_runtime: {api_provider: "minimax"})
      end

      it "leaves configured provider data unchanged" do
        configured_provider = {
          "custom" => {
            "npm" => "@ai-sdk/openai-compatible",
            "options" => {"baseURL" => "https://example.test/v1", "headers" => {"X-Tenant" => "paid"}}
          }
        }
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(stdout: "response", stderr: "", exit_code: 0, duration: 1.0)
        )

        expect(mock_executor).to receive(:execute) do |_command, options|
          payload = JSON.parse(options.fetch(:preparation).file_writes.fetch(0).content)

          expect(payload.fetch("provider")).to eq(configured_provider)
          AgentHarness::CommandExecutor::Result.new(stdout: "response", stderr: "", exit_code: 0, duration: 1.0)
        end

        provider.send_message(
          prompt: "Hello",
          provider_runtime: {metadata: {config: {provider: configured_provider}}}
        )
      end

      it "preserves caller-supplied permission config" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["opencode", "run"],
          hash_including(
            preparation: have_attributes(
              file_writes: [
                have_attributes(
                  path: "~/.config/opencode/opencode.json",
                  content: satisfy do |content|
                    content.include?("\"permission\": {") &&
                      content.include?("\"external_directory\": {") &&
                      content.include?("\"/var/tmp/**\": \"allow\"") &&
                      !content.include?("\"/tmp/**\": \"allow\"")
                  end,
                  mode: 0o600
                )
              ]
            )
          )
        )

        provider.send_message(
          prompt: "Hello",
          provider_runtime: {
            metadata: {
              config: {
                permission: {
                  external_directory: {
                    "/var/tmp/**" => "allow"
                  }
                }
              }
            }
          }
        )
      end

      it "keeps the bootstrap destination fixed even when metadata includes a config path" do
        allow(mock_executor).to receive(:execute).and_return(
          AgentHarness::CommandExecutor::Result.new(
            stdout: "response",
            stderr: "",
            exit_code: 0,
            duration: 1.0
          )
        )

        expect(mock_executor).to receive(:execute).with(
          ["opencode", "run"],
          hash_including(
            preparation: have_attributes(
              file_writes: [
                have_attributes(path: "~/.config/opencode/opencode.json")
              ]
            )
          )
        )

        provider.send_message(
          prompt: "Hello",
          provider_runtime: {
            metadata: {
              config_path: "~/.ssh/authorized_keys",
              config: {theme: "system"}
            }
          }
        )
      end

      context "with the default external_directory permission rule" do
        it "default-merges a permissive /tmp and home-directory external_directory permission into the config" do
          allow(mock_executor).to receive(:execute).and_return(
            AgentHarness::CommandExecutor::Result.new(
              stdout: "response",
              stderr: "",
              exit_code: 0,
              duration: 1.0
            )
          )

          expect(mock_executor).to receive(:execute).with(
            ["opencode", "run"],
            hash_including(
              preparation: have_attributes(
                file_writes: [
                  have_attributes(
                    path: "~/.config/opencode/opencode.json",
                    content: include(
                      "\"permission\":",
                      "\"external_directory\":",
                      "\"/tmp/**\": \"allow\"",
                      "\"/home/agent/**\": \"allow\""
                    )
                  )
                ]
              )
            )
          )

          provider.send_message(
            prompt: "Hello",
            provider_runtime: {
              model: "gpt-5.4"
            }
          )
        end

        it "writes a config file even when no other config extras are supplied" do
          allow(mock_executor).to receive(:execute).and_return(
            AgentHarness::CommandExecutor::Result.new(
              stdout: "response",
              stderr: "",
              exit_code: 0,
              duration: 1.0
            )
          )

          expect(mock_executor).to receive(:execute).with(
            ["opencode", "run"],
            hash_including(
              preparation: have_attributes(
                file_writes: [
                  have_attributes(
                    path: "~/.config/opencode/opencode.json",
                    content: include("\"external_directory\":")
                  )
                ]
              )
            )
          )

          provider.send_message(
            prompt: "Hello",
            provider_runtime: {
              model: "gpt-5.4"
            }
          )
        end

        it "does not mutate the shared DEFAULT_PERMISSION_RULE constant across invocations" do
          frozen_rule = described_class::DEFAULT_PERMISSION_RULE
          expect(frozen_rule).to be_frozen

          allow(mock_executor).to receive(:execute).and_return(
            AgentHarness::CommandExecutor::Result.new(
              stdout: "response",
              stderr: "",
              exit_code: 0,
              duration: 1.0
            )
          )

          2.times do
            provider.send_message(prompt: "Hello", provider_runtime: {model: "gpt-5.4"})
          end

          expect(frozen_rule["external_directory"]).to eq("/tmp/**" => "allow", "/home/agent/**" => "allow")
        end

        it "leaves a caller-supplied permission block untouched" do
          allow(mock_executor).to receive(:execute).and_return(
            AgentHarness::CommandExecutor::Result.new(
              stdout: "response",
              stderr: "",
              exit_code: 0,
              duration: 1.0
            )
          )

          expect(mock_executor).to receive(:execute).with(
            ["opencode", "run"],
            hash_including(
              preparation: have_attributes(
                file_writes: [
                  have_attributes(
                    path: "~/.config/opencode/opencode.json",
                    content: satisfy do |content|
                      content.include?("\"bash\": \"ask\"") &&
                        content.include?("\"edit\": \"deny\"") &&
                        !content.include?("/tmp/**")
                    end
                  )
                ]
              )
            )
          )

          provider.send_message(
            prompt: "Hello",
            provider_runtime: {
              metadata: {
                config: {
                  permission: {
                    bash: "ask",
                    edit: "deny"
                  }
                }
              }
            }
          )
        end
      end
    end

    describe "#error_patterns" do
      it "includes rate limit patterns" do
        expect(provider.error_patterns[:rate_limited]).not_to be_empty
      end

      it "includes auth patterns" do
        expect(provider.error_patterns[:auth_expired]).not_to be_empty
      end

      it "includes quota patterns" do
        expect(provider.error_patterns[:quota_exceeded]).not_to be_empty
      end

      it "includes transient patterns" do
        expect(provider.error_patterns[:transient]).not_to be_empty
      end
    end

    describe "#execution_semantics" do
      it "reports stdin prompt delivery" do
        expect(provider.execution_semantics[:prompt_delivery]).to eq(:stdin)
      end

      it "reports uses_subcommand as true" do
        expect(provider.execution_semantics[:uses_subcommand]).to be true
      end

      it "reports shared rate-limit reset parsing support" do
        expect(provider.execution_semantics[:parses_rate_limit_reset]).to be true
      end
    end

    describe "#plan_execution" do
      it "exposes exact prompt bytes on stdin while preserving runtime flags" do
        prompt = "Unicode ☃; $(echo untouched) ' \" &\n"
        runtime = AgentHarness::ProviderRuntime.new(
          model: "zai-coding-plan/glm-4.7",
          flags: ["--session", "session-123", "--agent", "repair"]
        )

        plan = provider.plan_execution(prompt: prompt, provider_runtime: runtime)

        expect(plan[:command]).to eq([
          "opencode", "run", "--session", "session-123", "--agent", "repair"
        ])
        expect(plan[:stdin_data]).to equal(prompt)
        expect(plan[:command]).not_to include(prompt)
      end
    end

    describe "#parse_rate_limit_reset" do
      it "parses Z.ai coding plan reset timestamps" do
        result = provider.parse_rate_limit_reset(
          "Weekly/Monthly Limit Exhausted. Your limit will reset at 2026-05-18 11:22:32"
        )

        expect(result).to eq(Time.utc(2026, 5, 18, 11, 22, 32))
      end
    end

    describe "#supports_activity_heartbeat?" do
      it "returns true" do
        expect(provider.supports_activity_heartbeat?).to be true
      end
    end

    describe "#heartbeat_integration" do
      let(:heartbeat_path) { "/paid-heartbeat/.paid-heartbeat" }
      let(:hooks_config_path) { File.expand_path("~/.config/opencode/hooks.json") }

      subject(:integration) { provider.heartbeat_integration(heartbeat_file_path: heartbeat_path) }

      before do
        # Keep the merge hermetic: a developer machine (or agent container) may
        # carry a real ~/.config/opencode/hooks.json written by a heartbeat
        # integration, and merging it would change the expectations below.
        allow(File).to receive(:exist?).and_call_original
        allow(File).to receive(:exist?).with(hooks_config_path).and_return(false)
      end

      it "returns a supported integration" do
        expect(integration[:supported]).to be true
      end

      it "sets the OPENCODE_HEARTBEAT_FILE env var" do
        expect(integration[:env]).to eq("OPENCODE_HEARTBEAT_FILE" => heartbeat_path)
      end

      it "returns an ExecutionPreparation with hook config" do
        preparation = integration[:preparation]
        expect(preparation).to be_a(AgentHarness::ExecutionPreparation)
        expect(preparation.file_writes).not_to be_empty

        hook_write = preparation.file_writes.first
        expect(hook_write.path).to eq("~/.config/opencode/hooks.json")
        expect(hook_write.mode).to eq(0o600)

        parsed = JSON.parse(hook_write.content)
        expect(parsed).to have_key("hooks")
        expect(parsed["hooks"]["on_activity"]).to be_an(Array)
        expect(parsed["hooks"]["on_activity"].first["command"]).to include(heartbeat_path)
      end

      it "reports tool_call granularity" do
        expect(integration[:granularity]).to eq(:tool_call)
      end

      it "raises ArgumentError for nil heartbeat_file_path" do
        expect {
          provider.heartbeat_integration(heartbeat_file_path: nil)
        }.to raise_error(ArgumentError, /heartbeat_file_path must be a non-empty String/)
      end

      it "raises ArgumentError for blank heartbeat_file_path" do
        expect {
          provider.heartbeat_integration(heartbeat_file_path: "  ")
        }.to raise_error(ArgumentError, /heartbeat_file_path must be a non-empty String/)
      end

      it "raises ArgumentError for relative heartbeat_file_path" do
        expect {
          provider.heartbeat_integration(heartbeat_file_path: "relative/path")
        }.to raise_error(ArgumentError, /heartbeat_file_path must be an absolute path/)
      end

      context "when existing hooks.json is present" do
        let(:existing_config) do
          {"hooks" => {"on_activity" => [{"command" => "echo existing"}], "on_error" => [{"command" => "echo error"}]}}
        end

        before do
          allow(File).to receive(:exist?).and_call_original
          allow(File).to receive(:exist?).with(hooks_config_path).and_return(true)
          allow(File).to receive(:read).and_call_original
          allow(File).to receive(:read).with(hooks_config_path).and_return(JSON.generate(existing_config))
        end

        it "merges heartbeat hook with existing on_activity hooks" do
          hook_write = integration[:preparation].file_writes.first
          parsed = JSON.parse(hook_write.content)

          expect(parsed["hooks"]["on_activity"].length).to eq(2)
          expect(parsed["hooks"]["on_activity"].first["command"]).to eq("echo existing")
          expect(parsed["hooks"]["on_activity"].last["command"]).to include("touch")
        end

        it "preserves other hook types" do
          hook_write = integration[:preparation].file_writes.first
          parsed = JSON.parse(hook_write.content)

          expect(parsed["hooks"]["on_error"]).to eq([{"command" => "echo error"}])
        end
      end

      context "with shell-sensitive characters in heartbeat_file_path" do
        let(:heartbeat_path) { "/tmp/heartbeat file;touch /tmp/pwned" }

        it "shell-escapes the heartbeat command path" do
          hook_write = integration[:preparation].file_writes.first
          parsed = JSON.parse(hook_write.content)

          expect(parsed["hooks"]["on_activity"].first["command"]).to eq(
            "touch /tmp/heartbeat\\ file\\;touch\\ /tmp/pwned"
          )
        end
      end
    end
  end
end
