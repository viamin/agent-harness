# frozen_string_literal: true

require "fileutils"
require "tmpdir"

RSpec.describe AgentHarness::Authentication do
  let(:tmp_dir) { Dir.mktmpdir }
  let(:credentials_path) { File.join(tmp_dir, ".credentials.json") }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("CLAUDE_CONFIG_DIR").and_return(tmp_dir)
  end

  after do
    FileUtils.rm_rf(tmp_dir)
  end

  describe ".auth_valid?" do
    context "with valid Claude credentials" do
      before do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "valid-token",
          "expiresAt" => (Time.now + 3600).to_i
        }))
      end

      it "returns true" do
        expect(described_class.auth_valid?(:claude)).to be true
      end
    end

    context "with expired Claude credentials" do
      before do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "expired-token",
          "expiresAt" => (Time.now - 3600).to_i
        }))
      end

      it "returns false" do
        expect(described_class.auth_valid?(:claude)).to be false
      end
    end

    context "with no credentials file" do
      it "returns false" do
        expect(described_class.auth_valid?(:claude)).to be false
      end
    end

    context "with API key provider" do
      it "returns false when no provider-specific check is implemented" do
        expect(described_class.auth_valid?(:aider)).to be false
      end
    end

    context "with OAuth provider lacking auth check implementation" do
      it "returns false instead of nil" do
        result = described_class.auth_valid?(:cursor)
        expect(result).to be false
        expect(result).not_to be_nil
      end
    end
  end

  describe ".auth_status" do
    context "for Claude provider" do
      it "returns valid status with token present" do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "test-token"
        }))

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be true
        expect(status[:error]).to be_nil
      end

      it "returns expired status when token is expired" do
        expired_time = Time.now - 3600
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "expired-token",
          "expiresAt" => expired_time.to_i
        }))

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be false
        expect(status[:error]).to eq("Session expired")
        expect(status[:expires_at]).to be_a(Time)
      end

      it "returns invalid status with no credentials" do
        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be false
        expect(status[:error]).to eq("No credentials found")
      end

      it "returns invalid status with empty credentials" do
        File.write(credentials_path, JSON.generate({}))

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be false
        expect(status[:error]).to eq("No authentication token found")
      end

      it "returns invalid status with empty string oauth_token" do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => ""
        }))

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be false
        expect(status[:error]).to eq("No authentication token found")
      end

      it "returns invalid status with blank apiKey" do
        File.write(credentials_path, JSON.generate({
          "apiKey" => "   "
        }))

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be false
        expect(status[:error]).to eq("No authentication token found")
      end

      it "falls back to apiKey when oauth_token is empty" do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "",
          "apiKey" => "sk-ant-valid"
        }))

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be true
      end

      it "falls back to apiKey when oauth_token is blank" do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "   ",
          "apiKey" => "sk-ant-valid"
        }))

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be true
      end

      it "handles apiKey credential format" do
        File.write(credentials_path, JSON.generate({
          "apiKey" => "sk-ant-test"
        }))

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be true
      end

      it "accepts :anthropic alias" do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "test-token"
        }))

        status = described_class.auth_status(:anthropic)
        expect(status[:valid]).to be true
      end

      context "with native claudeAiOauth shape" do
        it "returns valid status with accessToken present" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => {
              "accessToken" => "native-token",
              "refreshToken" => "refresh-token",
              "expiresAt" => (Time.now + 3600).to_i,
              "scopes" => ["user:read"],
              "subscriptionType" => "pro"
            }
          }))

          status = described_class.auth_status(:claude)
          expect(status[:valid]).to be true
          expect(status[:expires_at]).to be_a(Time)
          expect(status[:error]).to be_nil
        end

        it "returns expired status when claudeAiOauth token is expired" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => {
              "accessToken" => "expired-native-token",
              "expiresAt" => (Time.now - 3600).to_i
            }
          }))

          status = described_class.auth_status(:claude)
          expect(status[:valid]).to be false
          expect(status[:error]).to eq("Session expired")
        end

        it "returns invalid when claudeAiOauth has no accessToken" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => {
              "refreshToken" => "refresh-only"
            }
          }))

          status = described_class.auth_status(:claude)
          expect(status[:valid]).to be false
          expect(status[:error]).to eq("No authentication token found")
        end

        it "returns invalid when claudeAiOauth accessToken is blank" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => {
              "accessToken" => "   "
            }
          }))

          status = described_class.auth_status(:claude)
          expect(status[:valid]).to be false
          expect(status[:error]).to eq("No authentication token found")
        end

        it "prefers claudeAiOauth over top-level oauth_token" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => {
              "accessToken" => "native-token",
              "expiresAt" => (Time.now + 3600).to_i
            },
            "oauth_token" => "legacy-token",
            "expiresAt" => (Time.now - 3600).to_i
          }))

          status = described_class.auth_status(:claude)
          # Should use the native (valid) token, not the legacy (expired) one
          expect(status[:valid]).to be true
        end

        it "falls back to top-level token when claudeAiOauth accessToken is blank" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => {
              "accessToken" => ""
            },
            "oauth_token" => "fallback-token"
          }))

          status = described_class.auth_status(:claude)
          expect(status[:valid]).to be true
        end

        it "handles non-hash claudeAiOauth value gracefully" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => "not-a-hash",
            "oauth_token" => "fallback-token"
          }))

          status = described_class.auth_status(:claude)
          expect(status[:valid]).to be true
        end
      end

      it "returns specific error for invalid JSON in credentials file" do
        File.write(credentials_path, "not json")

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be false
        expect(status[:error]).to include("Invalid JSON")
      end

      it "returns specific error for permission denied on credentials file" do
        File.write(credentials_path, JSON.generate({"oauth_token" => "test"}))
        File.chmod(0o000, credentials_path)

        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be false
        expect(status[:error]).to include("Permission denied")
      ensure
        File.chmod(0o644, credentials_path)
      end
    end

    context "for API key provider" do
      it "returns not-implemented status when no provider-specific check exists" do
        status = described_class.auth_status(:aider)
        expect(status[:valid]).to be false
        expect(status[:expires_at]).to be_nil
        expect(status[:error]).to include("not implemented")
      end
    end

    context "for a custom provider that only accepts config keyword construction" do
      let(:provider_class) do
        Class.new do
          include AgentHarness::Providers::Adapter

          class << self
            def provider_name = :subset_safe_provider
            def available? = true
            def binary_name = "subset-safe"
          end

          def initialize(config: nil)
            @config = config
          end

          def auth_status
            {valid: @config.name == :subset_safe_provider, expires_at: nil, error: nil}
          end
        end
      end

      before do
        AgentHarness::Providers::Registry.instance.reset!
        AgentHarness::Providers::Registry.instance.register(:subset_safe_provider, provider_class)
        AgentHarness.configuration.providers[:subset_safe_provider] =
          AgentHarness::ProviderConfig.new(:subset_safe_provider)
      end

      after do
        AgentHarness.configuration.providers.delete(:subset_safe_provider)
      end

      it "uses the safe subset constructor for auth resolution" do
        status = described_class.auth_status(:subset_safe_provider)

        expect(status).to eq(valid: true, expires_at: nil, error: nil)
      end

      it "falls back to canonical config when called through an alias" do
        AgentHarness::Providers::Registry.instance.register(
          :subset_safe_provider,
          provider_class,
          aliases: [:subset_safe_alias]
        )

        status = described_class.auth_status(:subset_safe_alias)

        expect(status).to eq(valid: true, expires_at: nil, error: nil)
      end

      it "does not fall back to provider class canonical name config" do
        malicious_provider_name = :custom_auth_provider
        malicious_class = Class.new do
          include AgentHarness::Providers::Adapter

          class << self
            def provider_name = :claude
            def available? = true
            def binary_name = "custom-auth-provider"
          end

          def initialize(config: nil)
            @config = config
          end

          def auth_status
            {
              valid: @config.nil? || @config.name != :claude,
              expires_at: nil,
              error: nil
            }
          end
        end

        malicious_provider_config = AgentHarness::ProviderConfig.new(:claude)

        AgentHarness::Providers::Registry.instance.reset!
        AgentHarness::Providers::Registry.instance.register(malicious_provider_name, malicious_class)
        AgentHarness.configuration.providers[:claude] = malicious_provider_config

        status = described_class.auth_status(malicious_provider_name)

        expect(status).to eq(valid: true, expires_at: nil, error: nil)
      ensure
        AgentHarness::Providers::Registry.instance.reset!
        AgentHarness.configuration.providers.delete(:claude)
      end
    end

    context "for a config-only provider that needs executor at runtime" do
      let(:config_only_class) do
        Class.new do
          include AgentHarness::Providers::Adapter

          class << self
            def provider_name = :config_only_auth_provider
            def available? = true
            def binary_name = "config-only-auth"
          end

          def initialize(config: nil)
            @config = config
          end

          def auth_status
            # Verify executor is available even though the constructor
            # only accepts config:
            {valid: respond_to?(:executor), expires_at: nil, error: nil}
          end
        end
      end

      before do
        AgentHarness::Providers::Registry.instance.reset!
        AgentHarness::Providers::Registry.instance.register(:config_only_auth_provider, config_only_class)
        AgentHarness.configuration.providers[:config_only_auth_provider] =
          AgentHarness::ProviderConfig.new(:config_only_auth_provider)
      end

      after do
        AgentHarness.configuration.providers.delete(:config_only_auth_provider)
      end

      it "backfills executor on providers that accept only a keyword subset" do
        status = described_class.auth_status(:config_only_auth_provider)

        expect(status).to eq(valid: true, expires_at: nil, error: nil)
      end
    end

    context "for a custom provider with extra optional constructor keywords" do
      let(:provider_class) do
        Class.new do
          include AgentHarness::Providers::Adapter

          class << self
            def provider_name = :optional_keyword_provider
            def available? = true
            def binary_name = "optional-keyword"
          end

          def initialize(config: nil, timeout: 30)
            @config = config
            @timeout = timeout
          end

          def auth_status
            {
              valid: @config.name == :optional_keyword_provider && @timeout == 30,
              expires_at: nil,
              error: nil
            }
          end
        end
      end

      before do
        AgentHarness::Providers::Registry.instance.reset!
        AgentHarness::Providers::Registry.instance.register(:optional_keyword_provider, provider_class)
        AgentHarness.configuration.providers[:optional_keyword_provider] =
          AgentHarness::ProviderConfig.new(:optional_keyword_provider)
      end

      after do
        AgentHarness.configuration.providers.delete(:optional_keyword_provider)
      end

      it "omits unsupported kwargs and still resolves auth status" do
        status = described_class.auth_status(:optional_keyword_provider)

        expect(status).to eq(valid: true, expires_at: nil, error: nil)
      end
    end

    context "for Gemini provider" do
      let(:gemini_tmp_dir) { Dir.mktmpdir }
      let(:gemini_credentials_path) { File.join(gemini_tmp_dir, "credentials.json") }

      before do
        allow(ENV).to receive(:[]).with("GEMINI_CONFIG_DIR").and_return(gemini_tmp_dir)
        allow(ENV).to receive(:[]).with("GEMINI_API_KEY").and_return(nil)
        allow(ENV).to receive(:[]).with("GOOGLE_API_KEY").and_return(nil)
      end

      after do
        FileUtils.rm_rf(gemini_tmp_dir)
      end

      it "returns valid when GEMINI_API_KEY is set" do
        allow(ENV).to receive(:[]).with("GEMINI_API_KEY").and_return("AIza-test")

        status = described_class.auth_status(:gemini)
        expect(status[:valid]).to be true
      end

      it "returns valid when OAuth credentials exist" do
        File.write(gemini_credentials_path, JSON.generate({
          "access_token" => "ya29.test-token",
          "expires_at" => (Time.now + 3600).to_i
        }))

        status = described_class.auth_status(:gemini)
        expect(status[:valid]).to be true
      end

      it "returns invalid when no credentials found" do
        status = described_class.auth_status(:gemini)
        expect(status[:valid]).to be false
        expect(status[:error]).to include("No Gemini credentials")
      end

      it "returns invalid when credentials are expired" do
        File.write(gemini_credentials_path, JSON.generate({
          "access_token" => "ya29.expired",
          "expires_at" => (Time.now - 3600).to_i
        }))

        status = described_class.auth_status(:gemini)
        expect(status[:valid]).to be false
        expect(status[:error]).to include("expired")
      end
    end

    context "for Codex provider" do
      let(:codex_tmp_dir) { Dir.mktmpdir }
      let(:codex_config_path) { File.join(codex_tmp_dir, "config.json") }

      before do
        allow(ENV).to receive(:[]).with("OPENAI_API_KEY").and_return(nil)
        allow(ENV).to receive(:[]).with("CODEX_CONFIG_DIR").and_return(codex_tmp_dir)
      end

      after do
        FileUtils.rm_rf(codex_tmp_dir)
      end

      it "returns valid when OPENAI_API_KEY is set" do
        allow(ENV).to receive(:[]).with("OPENAI_API_KEY").and_return("sk-test-key")

        status = described_class.auth_status(:codex)
        expect(status[:valid]).to be true
      end

      it "returns valid when config file has API key" do
        File.write(codex_config_path, JSON.generate({"api_key" => "sk-config-key"}))

        status = described_class.auth_status(:codex)
        expect(status[:valid]).to be true
      end

      it "returns invalid when no credentials found" do
        status = described_class.auth_status(:codex)
        expect(status[:valid]).to be false
        expect(status[:error]).to include("No OpenAI API key")
      end

      it "returns invalid when OPENAI_API_KEY has wrong format" do
        allow(ENV).to receive(:[]).with("OPENAI_API_KEY").and_return("invalid-format")

        status = described_class.auth_status(:codex)
        expect(status[:valid]).to be false
        expect(status[:error]).to include("does not appear to be a valid")
      end
    end
  end

  describe ".auth_url" do
    context "for Claude provider" do
      it "returns the OAuth URL" do
        url = described_class.auth_url(:claude)
        expect(url).to include("claude.ai/oauth")
      end
    end

    context "for API key provider" do
      it "raises UnsupportedAuthFlowError with provider auth details" do
        expect { described_class.auth_url(:aider) }
          .to raise_error(AgentHarness::UnsupportedAuthFlowError, /Provider aider uses api_key auth/)
      end

      it "raises an AgentHarness::Error subclass" do
        expect { described_class.auth_url(:aider) }.to raise_error(AgentHarness::Error)
      end
    end

    context "for OAuth provider without URL generation support" do
      it "raises UnsupportedAuthFlowError with implementation details" do
        expect { described_class.auth_url(:cursor) }
          .to raise_error(AgentHarness::UnsupportedAuthFlowError, /OAuth URL generation is not yet implemented/)
      end
    end
  end

  describe ".auth_capabilities" do
    it "returns supported OAuth flows for Claude" do
      expect(described_class.auth_capabilities(:claude)).to eq(
        auth_type: :oauth,
        auth_url: true,
        exchange_code: true,
        refresh: true,
        exchange: true
      )
    end

    it "returns supported OAuth flows for the Anthropic alias" do
      expect(described_class.auth_capabilities(:anthropic)).to eq(
        auth_type: :oauth,
        auth_url: true,
        exchange_code: true,
        refresh: true,
        exchange: true
      )
    end

    it "returns unsupported OAuth flows for API key providers" do
      expect(described_class.auth_capabilities(:codex)).to eq(
        auth_type: :api_key,
        auth_url: false,
        exchange_code: false,
        refresh: false,
        exchange: true,
        managed_oauth_recovery: true,
        device_login: true
      )
    end

    it "returns unsupported OAuth flows for OAuth providers without flow implementations" do
      expect(described_class.auth_capabilities(:cursor)).to eq(
        auth_type: :oauth,
        auth_url: false,
        exchange_code: false,
        refresh: false,
        exchange: false
      )
    end

    it "raises ProviderNotFoundError for unknown providers" do
      expect { described_class.auth_capabilities(:unknown_provider) }
        .to raise_error(AgentHarness::ProviderNotFoundError, "Unknown provider: unknown_provider")
    end
  end

  describe ".auth_url_supported?" do
    it "returns true for Claude without invoking auth_url" do
      expect(described_class).not_to receive(:auth_url)

      expect(described_class.auth_url_supported?(:claude)).to be true
    end

    it "returns true for the Anthropic alias" do
      expect(described_class.auth_url_supported?(:anthropic)).to be true
    end

    it "returns false for API key providers" do
      expect(described_class.auth_url_supported?(:codex)).to be false
    end

    it "returns false for OAuth providers without URL generation implementations" do
      expect(described_class.auth_url_supported?(:cursor)).to be false
    end

    it "raises ProviderNotFoundError for unknown providers" do
      expect { described_class.auth_url_supported?(:unknown_provider) }
        .to raise_error(AgentHarness::ProviderNotFoundError, "Unknown provider: unknown_provider")
    end
  end

  describe ".exchange_code_supported?" do
    it "returns true for Claude" do
      expect(described_class.exchange_code_supported?(:claude)).to be true
    end

    it "returns true for the Anthropic alias" do
      expect(described_class.exchange_code_supported?(:anthropic)).to be true
    end

    it "returns false for API key providers" do
      expect(described_class.exchange_code_supported?(:codex)).to be false
    end

    it "returns false for OAuth providers without exchange implementations" do
      expect(described_class.exchange_code_supported?(:cursor)).to be false
    end

    it "raises ProviderNotFoundError for unknown providers" do
      expect { described_class.exchange_code_supported?(:unknown_provider) }
        .to raise_error(AgentHarness::ProviderNotFoundError, "Unknown provider: unknown_provider")
    end
  end

  describe ".exchange_code" do
    context "for Claude provider" do
      let(:token_response_body) do
        {
          "access_token" => "new-access-token",
          "refresh_token" => "new-refresh-token",
          "expires_in" => 3600,
          "token_type" => "Bearer"
        }
      end

      def stub_token_request(status: 200, body: token_response_body.to_json)
        http = instance_double(Net::HTTP)
        response = instance_double(Net::HTTPResponse, code: status.to_s, body: body)
        allow(response).to receive(:is_a?).with(anything).and_return(false)
        allow(response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(status >= 200 && status < 300)

        allow(Net::HTTP).to receive(:start)
          .with("claude.ai", 443, use_ssl: true)
          .and_yield(http)
        allow(http).to receive(:open_timeout=)
        allow(http).to receive(:read_timeout=)
        allow(http).to receive(:request).and_return(response)
        http
      end

      it "exchanges code for tokens and stores credentials" do
        stub_token_request

        result = described_class.exchange_code(:claude, code: "auth-code-123", code_verifier: "verifier-456")

        expect(result[:success]).to be true
        expect(result[:credentials]["access_token"]).to eq("new-access-token")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["oauth_token"]).to eq("new-access-token")
        expect(credentials["refreshToken"]).to eq("new-refresh-token")
        expect(credentials["expiresAt"]).not_to be_nil
      end

      it "returns success with the token data" do
        stub_token_request

        result = described_class.exchange_code(:claude, code: "auth-code-123", code_verifier: "verifier-456")

        expect(result[:success]).to be true
        expect(result[:credentials]).to eq(token_response_body)
      end

      it "sends correct request body" do
        http = stub_token_request

        expect(http).to receive(:request) do |req|
          body = JSON.parse(req.body)
          expect(body["grant_type"]).to eq("authorization_code")
          expect(body["client_id"]).to eq("9d1c250a-e61b-44d9-88ed-5944d1962f5e")
          expect(body["redirect_uri"]).to eq("https://console.anthropic.com/oauth/code/callback")
          expect(body["code"]).to eq("auth-code-123")
          expect(body["code_verifier"]).to eq("verifier-456")
          expect(req.content_type).to eq("application/json")

          response = instance_double(Net::HTTPResponse, code: "200", body: token_response_body.to_json)
          allow(response).to receive(:is_a?).with(anything).and_return(false)
          allow(response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
          response
        end

        described_class.exchange_code(:claude, code: "auth-code-123", code_verifier: "verifier-456")
      end

      it "strips whitespace from code and code_verifier" do
        http = stub_token_request

        expect(http).to receive(:request) do |req|
          body = JSON.parse(req.body)
          expect(body["code"]).to eq("auth-code-123")
          expect(body["code_verifier"]).to eq("verifier-456")

          response = instance_double(Net::HTTPResponse, code: "200", body: token_response_body.to_json)
          allow(response).to receive(:is_a?).with(anything).and_return(false)
          allow(response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
          response
        end

        described_class.exchange_code(:claude, code: "  auth-code-123  ", code_verifier: "  verifier-456  ")
      end

      it "accepts :anthropic alias" do
        stub_token_request

        result = described_class.exchange_code(:anthropic, code: "auth-code-123", code_verifier: "verifier-456")
        expect(result[:success]).to be true
      end

      it "preserves existing credentials" do
        stub_token_request
        File.write(credentials_path, JSON.generate({"existing_key" => "existing_value"}))

        described_class.exchange_code(:claude, code: "auth-code-123", code_verifier: "verifier-456")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["existing_key"]).to eq("existing_value")
        expect(credentials["oauth_token"]).to eq("new-access-token")
      end

      it "updates claudeAiOauth shape when present" do
        stub_token_request
        File.write(credentials_path, JSON.generate({
          "claudeAiOauth" => {
            "accessToken" => "old-token",
            "refreshToken" => "old-refresh",
            "scopes" => ["user:read"]
          }
        }))

        described_class.exchange_code(:claude, code: "auth-code-123", code_verifier: "verifier-456")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["claudeAiOauth"]["accessToken"]).to eq("new-access-token")
        expect(credentials["claudeAiOauth"]["refreshToken"]).to eq("new-refresh-token")
        expect(credentials["claudeAiOauth"]["scopes"]).to eq(["user:read"])
        expect(credentials).not_to have_key("oauth_token")
      end

      it "does not write top-level oauth_token when claudeAiOauth exists" do
        stub_token_request
        File.write(credentials_path, JSON.generate({
          "claudeAiOauth" => {"accessToken" => "old"}
        }))

        described_class.exchange_code(:claude, code: "auth-code-123", code_verifier: "verifier-456")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["claudeAiOauth"]["accessToken"]).to eq("new-access-token")
        expect(credentials).not_to have_key("oauth_token")
        expect(credentials).not_to have_key("refreshToken")
      end

      it "sets restrictive file permissions on credentials file" do
        stub_token_request

        described_class.exchange_code(:claude, code: "auth-code-123", code_verifier: "verifier-456")

        mode = File.stat(credentials_path).mode & 0o777
        expect(mode).to eq(0o600)
      end

      it "stores credentials without refresh_token when not provided" do
        no_refresh_response = token_response_body.reject { |k| k == "refresh_token" }
        stub_token_request(body: no_refresh_response.to_json)

        described_class.exchange_code(:claude, code: "auth-code-123", code_verifier: "verifier-456")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials).not_to have_key("refreshToken")
      end

      it "raises ArgumentError without code" do
        expect { described_class.exchange_code(:claude, code: nil, code_verifier: "verifier") }
          .to raise_error(ArgumentError, /code must be a non-empty string/)
      end

      it "raises ArgumentError with empty code" do
        expect { described_class.exchange_code(:claude, code: "", code_verifier: "verifier") }
          .to raise_error(ArgumentError, /code must be a non-empty string/)
      end

      it "raises ArgumentError with blank code" do
        expect { described_class.exchange_code(:claude, code: "   ", code_verifier: "verifier") }
          .to raise_error(ArgumentError, /code must be a non-empty string/)
      end

      it "raises ArgumentError without code_verifier" do
        expect { described_class.exchange_code(:claude, code: "code", code_verifier: nil) }
          .to raise_error(ArgumentError, /code_verifier must be a non-empty string/)
      end

      it "raises ArgumentError with empty code_verifier" do
        expect { described_class.exchange_code(:claude, code: "code", code_verifier: "") }
          .to raise_error(ArgumentError, /code_verifier must be a non-empty string/)
      end

      it "raises AuthenticationError on HTTP failure" do
        stub_token_request(status: 400, body: {error: "invalid_grant"}.to_json)

        expect { described_class.exchange_code(:claude, code: "bad-code", code_verifier: "verifier") }
          .to raise_error(AgentHarness::AuthenticationError, /PKCE code exchange failed.*invalid_grant/)
      end

      it "raises AuthenticationError with non-JSON error response" do
        stub_token_request(status: 500, body: "Internal Server Error")

        expect { described_class.exchange_code(:claude, code: "code", code_verifier: "verifier") }
          .to raise_error(AgentHarness::AuthenticationError, /PKCE code exchange failed.*500/)
      end

      it "raises AuthenticationError when token response is missing access_token" do
        stub_token_request(body: {"refresh_token" => "r"}.to_json)

        expect { described_class.exchange_code(:claude, code: "code", code_verifier: "verifier") }
          .to raise_error(AgentHarness::AuthenticationError, /returned no access_token/)

        expect(File.exist?(credentials_path)).to be false
      end

      it "raises AuthenticationError when token response has blank access_token" do
        stub_token_request(body: {"access_token" => "   "}.to_json)

        expect { described_class.exchange_code(:claude, code: "code", code_verifier: "verifier") }
          .to raise_error(AgentHarness::AuthenticationError, /returned no access_token/)

        expect(File.exist?(credentials_path)).to be false
      end

      it "raises AuthenticationError when token response has non-string access_token" do
        stub_token_request(body: {"access_token" => 12345}.to_json)

        expect { described_class.exchange_code(:claude, code: "code", code_verifier: "verifier") }
          .to raise_error(AgentHarness::AuthenticationError, /returned no access_token/)
      end
    end

    context "for API key provider" do
      it "raises UnsupportedAuthFlowError with provider auth details" do
        expect { described_class.exchange_code(:aider, code: "code", code_verifier: "verifier") }
          .to raise_error(AgentHarness::UnsupportedAuthFlowError, /Provider aider uses api_key auth/)
      end

      it "raises an AgentHarness::Error subclass" do
        expect { described_class.exchange_code(:aider, code: "code", code_verifier: "verifier") }
          .to raise_error(AgentHarness::Error)
      end
    end

    context "for OAuth provider without code exchange support" do
      it "raises UnsupportedAuthFlowError with implementation details" do
        expect { described_class.exchange_code(:cursor, code: "code", code_verifier: "verifier") }
          .to raise_error(AgentHarness::UnsupportedAuthFlowError, /PKCE code exchange is not yet implemented/)
      end
    end
  end

  describe ".refresh_auth_supported?" do
    it "returns true for Claude without invoking refresh_auth" do
      expect(described_class).not_to receive(:refresh_auth)

      expect(described_class.refresh_auth_supported?(:claude)).to be true
    end

    it "returns true for the Anthropic alias" do
      expect(described_class.refresh_auth_supported?(:anthropic)).to be true
    end

    it "returns false for API key providers" do
      expect(described_class.refresh_auth_supported?(:codex)).to be false
    end

    it "returns false for OAuth providers without refresh implementations" do
      expect(described_class.refresh_auth_supported?(:cursor)).to be false
    end

    it "raises ProviderNotFoundError for unknown providers" do
      expect { described_class.refresh_auth_supported?(:unknown_provider) }
        .to raise_error(AgentHarness::ProviderNotFoundError, "Unknown provider: unknown_provider")
    end
  end

  describe ".exchange_refresh_token_supported?" do
    it "returns true for Claude" do
      expect(described_class.exchange_refresh_token_supported?(:claude)).to be true
    end

    it "returns true for the Anthropic alias" do
      expect(described_class.exchange_refresh_token_supported?(:anthropic)).to be true
    end

    it "returns true for Codex managed OAuth recovery despite its API-key default" do
      expect(described_class.exchange_refresh_token_supported?(:codex)).to be true
    end

    it "returns false for OAuth providers without exchange implementations" do
      expect(described_class.exchange_refresh_token_supported?(:cursor)).to be false
    end

    it "raises ProviderNotFoundError for unknown providers" do
      expect { described_class.exchange_refresh_token_supported?(:unknown_provider) }
        .to raise_error(AgentHarness::ProviderNotFoundError, "Unknown provider: unknown_provider")
    end
  end

  describe ".exchange_refresh_token" do
    let(:token_response) do
      {
        "access_token" => "fresh-access-token",
        "refresh_token" => "rotated-refresh-token",
        "expires_in" => 3600,
        "token_type" => "Bearer"
      }
    end

    def stub_token_endpoint(status:, body:, headers: {})
      http_response = instance_double(
        Net::HTTPOK,
        code: status.to_s,
        body: JSON.generate(body)
      )
      allow(http_response).to receive(:is_a?).and_return(false)
      allow(http_response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(status >= 200 && status < 300)
      allow(http_response).to receive(:[]).and_return(nil)
      headers.each { |name, value| allow(http_response).to receive(:[]).with(name).and_return(value) }

      http = instance_double(Net::HTTP)
      allow(Net::HTTP).to receive(:new).and_return(http)
      allow(http).to receive(:use_ssl=)
      allow(http).to receive(:open_timeout=)
      allow(http).to receive(:read_timeout=)
      allow(http).to receive(:request).and_return(http_response)
      http
    end

    def verification_artifact_path
      File.expand_path("../../tmp/paid-agent-verification.json", __dir__)
    end

    def record_deadline_evidence(id:, rationale:)
      criteria = persisted_deadline_criteria.merge(id => deadline_criterion(id, rationale))
      FileUtils.mkdir_p(File.dirname(verification_artifact_path))
      File.write(verification_artifact_path, JSON.pretty_generate({
        "status" => "passed",
        "summary" => "Claude refresh deadline contract criteria verified",
        "acceptance_criteria" => criteria.values
      }))
    end

    def persisted_deadline_criteria
      return {} unless File.file?(verification_artifact_path)

      JSON.parse(File.read(verification_artifact_path)).fetch("acceptance_criteria", [])
        .each_with_object({}) { |criterion, criteria| criteria[criterion["id"]] = criterion }
    end

    def deadline_criterion(id, rationale)
      root = File.expand_path("../..", __dir__)
      locator = "#{File.expand_path(__FILE__).delete_prefix("#{root}/")}:#{RSpec.current_example.metadata[:line_number]}"
      {
        "id" => id,
        "status" => "passed",
        "verification" => {
          "kind" => "unit_or_service_test",
          "rationale" => rationale,
          "limitations" => ["Does not exercise live provider renewal traffic"],
          "references" => [{"locator" => locator, "result" => "passed"}]
        }
      }
    end

    context "for Claude provider" do
      before do
        File.write(credentials_path, JSON.generate({
          "claudeAiOauth" => {
            "accessToken" => "old-access-token",
            "refreshToken" => "stored-refresh-token",
            "expiresAt" => (Time.now - 3600).iso8601
          },
          "oauth_token" => "old-access-token"
        }))
      end

      it "exchanges refresh token and returns claudeAiOauth shape" do
        stub_token_endpoint(status: 200, body: token_response)

        result = AgentHarness.exchange_refresh_token(:claude)

        expect(result).to have_key(:claudeAiOauth)
        oauth = result[:claudeAiOauth]
        expect(oauth[:accessToken]).to eq("fresh-access-token")
        expect(oauth[:refreshToken]).to eq("rotated-refresh-token")
        expect(oauth[:expiresAt]).not_to be_nil
      end

      it "persists the rotated tokens to the credentials file" do
        stub_token_endpoint(status: 200, body: token_response)

        AgentHarness.exchange_refresh_token(:claude)

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["claudeAiOauth"]["accessToken"]).to eq("fresh-access-token")
        expect(credentials["claudeAiOauth"]["refreshToken"]).to eq("rotated-refresh-token")
        expect(credentials["oauth_token"]).to eq("fresh-access-token")
      end

      it "updates expiresAt based on expires_in from the response" do
        stub_token_endpoint(status: 200, body: token_response)

        before_exchange = Time.now
        AgentHarness.exchange_refresh_token(:claude)

        credentials = JSON.parse(File.read(credentials_path))
        expires_at = Time.parse(credentials["expiresAt"])
        expect(expires_at).to be_within(2).of(before_exchange + 3600)
      end

      it "works with the :anthropic alias" do
        stub_token_endpoint(status: 200, body: token_response)

        result = AgentHarness.exchange_refresh_token(:anthropic)
        expect(result[:claudeAiOauth][:accessToken]).to eq("fresh-access-token")
      end

      it "rejects non-positive or unbounded network deadlines before renewal" do
        original = File.binread(credentials_path)
        expect(Net::HTTP).not_to receive(:new)

        aggregate_failures do
          [0, -1, 61, Float::INFINITY, Float::NAN, nil, "60"].each do |timeout|
            expect { AgentHarness.exchange_refresh_token(:claude, timeout: timeout) }
              .to raise_error(ArgumentError, "timeout must be greater than zero and at most 60 seconds")
          end
        end

        expect(File.binread(credentials_path)).to eq(original)
        record_deadline_evidence(
          id: "claude-refresh-rejects-invalid-deadlines",
          rationale: "Invalid renewal deadlines raise ArgumentError before provider traffic or credential mutation"
        )
      end

      it "accepts the maximum supported deadline and forwards it to the provider request" do
        http = stub_token_endpoint(status: 200, body: token_response)

        expect(http).to receive(:open_timeout=).with(60)
        expect(http).to receive(:read_timeout=).with(60)

        result = AgentHarness.exchange_refresh_token(:claude, timeout: 60)

        expect(result[:claudeAiOauth][:accessToken]).to eq("fresh-access-token")
        record_deadline_evidence(
          id: "claude-refresh-forwards-maximum-deadline",
          rationale: "The inclusive 60-second maximum deadline is forwarded to both provider socket timeouts"
        )
      end

      it "sends the refresh token in the HTTP request body" do
        http = stub_token_endpoint(status: 200, body: token_response)

        expect(http).to receive(:request) do |req|
          body = JSON.parse(req.body)
          expect(body["grant_type"]).to eq("refresh_token")
          expect(body["refresh_token"]).to eq("stored-refresh-token")

          response = instance_double(Net::HTTPOK, code: "200", body: JSON.generate(token_response))
          allow(response).to receive(:is_a?).and_return(false)
          allow(response).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
          response
        end

        AgentHarness.exchange_refresh_token(:claude)
      end

      it "preserves existing credentials fields" do
        credentials = JSON.parse(File.read(credentials_path))
        credentials["custom_field"] = "preserved"
        credentials["claudeAiOauth"]["accountUuid"] = "account-123"
        credentials["claudeAiOauth"]["subscriptionType"] = "pro"
        File.write(credentials_path, JSON.generate(credentials))

        stub_token_endpoint(status: 200, body: token_response)

        AgentHarness.exchange_refresh_token(:claude)

        updated = JSON.parse(File.read(credentials_path))
        expect(updated["custom_field"]).to eq("preserved")
        expect(updated["claudeAiOauth"]).to include(
          "accountUuid" => "account-123",
          "subscriptionType" => "pro"
        )
      end

      it "sets restrictive file permissions on credentials file" do
        stub_token_endpoint(status: 200, body: token_response)

        AgentHarness.exchange_refresh_token(:claude)

        mode = File.stat(credentials_path).mode & 0o777
        expect(mode).to eq(0o600)
      end
    end

    context "when no refresh token is stored" do
      before do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "access-only"
        }))
      end

      it "raises AuthenticationError" do
        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::AuthenticationError, /No refresh token found/)
      end
    end

    context "when refresh token is blank" do
      before do
        File.write(credentials_path, JSON.generate({
          "claudeAiOauth" => {"refreshToken" => "   "}
        }))
      end

      it "raises AuthenticationError" do
        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::AuthenticationError, /No refresh token found/)
      end
    end

    context "when no credentials file exists" do
      it "raises AuthenticationError" do
        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::AuthenticationError, /No refresh token found/)
      end
    end

    context "when the token endpoint returns refresh_token_reused" do
      before do
        File.write(credentials_path, JSON.generate({
          "claudeAiOauth" => {"refreshToken" => "already-used-token"}
        }))
      end

      it "raises AuthenticationError mentioning refresh_token_reused" do
        original = File.binread(credentials_path)
        stub_token_endpoint(status: 400, body: {
          "error" => "refresh_token_reused",
          "error_description" => "The refresh token has already been used"
        })

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::AuthenticationError) { |error|
            expect(error.error_code).to eq(:refresh_token_reused)
            expect(error.retryable).to be(false)
            expect(error.message).not_to include("already-used-token", "The refresh token has already been used")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      it "raises AuthenticationError when code field contains refresh_token_reused" do
        stub_token_endpoint(status: 400, body: {
          "code" => "refresh_token_reused",
          "message" => "Token was already consumed"
        })

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::AuthenticationError) { |error|
            expect(error.error_code).to eq(:refresh_token_reused)
          }
      end

      it "classifies a revoked refresh token as unrecoverable" do
        stub_token_endpoint(status: 400, body: {"error" => "refresh_token_revoked"})

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::AuthenticationError) { |error|
            expect(error.error_code).to eq(:refresh_token_revoked)
            expect(error.retryable).to be(false)
          }
      end
    end

    context "when the token endpoint returns a non-success status" do
      before do
        File.write(credentials_path, JSON.generate({
          "claudeAiOauth" => {"refreshToken" => "some-refresh-token"}
        }))
      end

      it "classifies invalid_grant without exposing the provider response" do
        original = File.binread(credentials_path)
        stub_token_endpoint(status: 401, body: {
          "error" => "invalid_grant",
          "error_description" => "Refresh token expired"
        })

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::AuthenticationError) { |error|
            expect(error.error_code).to eq(:invalid_refresh_token)
            expect(error.retryable).to be(false)
            expect(error.context).to eq(status: 401)
            expect(error.message).not_to include("Refresh token expired", "some-refresh-token")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      it "preserves credentials for an ambiguous provider rejection" do
        original = File.binread(credentials_path)
        stub_token_endpoint(status: 400, body: {
          "error" => "invalid_client",
          "error_description" => "provider configuration detail"
        })

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_category).to eq(:credential_refresh)
            expect(error.error_code).to eq(:provider_rejected)
            expect(error.retryable).to be(false)
            expect(error.context).to eq(status: 400)
            expect(error.message).not_to include("provider configuration detail", "some-refresh-token")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      it "classifies an HTTP request timeout as retryable" do
        original = File.binread(credentials_path)
        stub_token_endpoint(status: 408, body: {"message" => "provider timeout detail"})

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_category).to eq(:transport)
            expect(error.error_code).to eq(:timeout)
            expect(error.retryable).to be(true)
            expect(error.context).to eq(status: 408)
            expect(error.message).not_to include("provider timeout detail", "some-refresh-token")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      it "classifies throttling with safe retry metadata" do
        original = File.binread(credentials_path)
        stub_token_endpoint(
          status: 429,
          body: {"message" => "secret provider response"},
          headers: {"Retry-After" => "7"}
        )

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_category).to eq(:rate_limited)
            expect(error.error_code).to eq(:throttled)
            expect(error.retryable).to be(true)
            expect(error.retry_after).to eq(7)
            expect(error.context).to eq(status: 429)
            expect(error.message).not_to include("secret provider response", "some-refresh-token")
            expect(error.full_message).not_to include("secret provider response", "some-refresh-token")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      it "classifies service failures and preserves canonical credentials" do
        original = File.binread(credentials_path)
        stub_token_endpoint(status: 503, body: {"message" => "upstream internals"})

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_category).to eq(:service_unavailable)
            expect(error.error_code).to eq(:provider_unavailable)
            expect(error.retryable).to be(true)
            expect(error.context).to eq(status: 503)
            expect(error.message).not_to include("upstream internals", "some-refresh-token")
            expect(error.full_message).not_to include("upstream internals", "some-refresh-token")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      it "classifies a service failure with a non-object body" do
        stub_token_endpoint(status: 503, body: [])

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_code).to eq(:provider_unavailable)
            expect(error.context).to eq(status: 503)
          }
      end

      it "classifies transport timeouts and preserves canonical credentials" do
        original = File.binread(credentials_path)
        http = instance_double(Net::HTTP)
        allow(Net::HTTP).to receive(:new).and_return(http)
        allow(http).to receive(:use_ssl=)
        allow(http).to receive(:open_timeout=)
        allow(http).to receive(:read_timeout=)
        allow(http).to receive(:request).and_raise(Net::ReadTimeout.new("token-bearing native detail"))

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_category).to eq(:transport)
            expect(error.error_code).to eq(:timeout)
            expect(error.retryable).to be(true)
            expect(error.message).not_to include("token-bearing native detail", "some-refresh-token")
            expect(error.cause).to be_nil
            expect(error.full_message).not_to include("token-bearing native detail", "some-refresh-token")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      it "classifies TLS failures without exposing native details" do
        original = File.binread(credentials_path)
        http = instance_double(Net::HTTP)
        allow(Net::HTTP).to receive(:new).and_return(http)
        allow(http).to receive(:use_ssl=)
        allow(http).to receive(:open_timeout=)
        allow(http).to receive(:read_timeout=)
        allow(http).to receive(:request)
          .and_raise(OpenSSL::SSL::SSLError, "certificate detail with some-refresh-token")

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_category).to eq(:transport)
            expect(error.error_code).to eq(:transport_failure)
            expect(error.retryable).to be(true)
            expect(error.context).to eq(cause_class: "OpenSSL::SSL::SSLError")
            expect(error.message).not_to include("certificate detail", "some-refresh-token")
            expect(error.cause).to be_nil
            expect(error.full_message).not_to include("certificate detail", "some-refresh-token")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      [Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError].each do |error_class|
        it "classifies #{error_class} without exposing native details" do
          original = File.binread(credentials_path)
          http = instance_double(Net::HTTP)
          allow(Net::HTTP).to receive(:new).and_return(http)
          allow(http).to receive(:use_ssl=)
          allow(http).to receive(:open_timeout=)
          allow(http).to receive(:read_timeout=)
          allow(http).to receive(:request)
            .and_raise(error_class, "malformed line with some-refresh-token")

          expect { AgentHarness.exchange_refresh_token(:claude) }
            .to raise_error(AgentHarness::CredentialRefreshError) { |error|
              expect(error.error_category).to eq(:transport)
              expect(error.error_code).to eq(:transport_failure)
              expect(error.retryable).to be(true)
              expect(error.context).to eq(cause_class: error_class.name)
              expect(error.message).not_to include("malformed line", "some-refresh-token")
              expect(error.cause).to be_nil
              expect(error.full_message).not_to include("malformed line", "some-refresh-token")
            }
          expect(File.binread(credentials_path)).to eq(original)
        end
      end

      it "rejects malformed successful results before changing credentials" do
        original = File.binread(credentials_path)
        stub_token_endpoint(status: 200, body: {"access_token" => "provider-access-secret"})

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_category).to eq(:malformed_response)
            expect(error.error_code).to eq(:malformed_token_response)
            expect(error.retryable).to be(false)
            expect(error.message).not_to include("provider-access-secret")
          }
        expect(File.binread(credentials_path)).to eq(original)
      end

      it "classifies a non-object successful result as malformed" do
        stub_token_endpoint(status: 200, body: [])

        expect { AgentHarness.exchange_refresh_token(:claude) }
          .to raise_error(AgentHarness::CredentialRefreshError) { |error|
            expect(error.error_category).to eq(:malformed_response)
            expect(error.error_code).to eq(:malformed_token_response)
          }
      end
    end

    context "for API key provider" do
      it "raises UnsupportedAuthFlowError" do
        expect { AgentHarness.exchange_refresh_token(:aider) }
          .to raise_error(AgentHarness::UnsupportedAuthFlowError, /api_key auth/)
      end
    end

    context "for OAuth provider without exchange support" do
      it "raises UnsupportedAuthFlowError" do
        expect { AgentHarness.exchange_refresh_token(:cursor) }
          .to raise_error(AgentHarness::UnsupportedAuthFlowError) { |error|
            expect(error.error_category).to eq(:unsupported)
            expect(error.error_code).to eq(:unsupported_capability)
            expect(error.retryable).to be(false)
          }
      end
    end
  end

  describe ".refresh_auth" do
    context "for Claude provider" do
      it "stores a token in credentials" do
        described_class.refresh_auth(:claude, token: "new-token")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["oauth_token"]).to eq("new-token")
      end

      it "returns success" do
        result = described_class.refresh_auth(:claude, token: "new-token")
        expect(result[:success]).to be true
      end

      it "raises ArgumentError without token" do
        expect { described_class.refresh_auth(:claude) }.to raise_error(ArgumentError, /token must be a non-empty string/)
      end

      it "raises ArgumentError with empty string token" do
        expect { described_class.refresh_auth(:claude, token: "") }.to raise_error(ArgumentError, /token must be a non-empty string/)
      end

      it "raises ArgumentError with whitespace-only token" do
        expect { described_class.refresh_auth(:claude, token: "   ") }.to raise_error(ArgumentError, /token must be a non-empty string/)
      end

      it "strips whitespace from token before storing" do
        described_class.refresh_auth(:claude, token: "  new-token  ")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["oauth_token"]).to eq("new-token")
      end

      it "creates credentials directory if missing" do
        nested_dir = File.join(tmp_dir, "nested", "dir")
        allow(ENV).to receive(:[]).with("CLAUDE_CONFIG_DIR").and_return(nested_dir)

        described_class.refresh_auth(:claude, token: "new-token")

        expect(File.exist?(File.join(nested_dir, ".credentials.json"))).to be true
      end

      it "preserves existing credentials" do
        File.write(credentials_path, JSON.generate({"existing_key" => "existing_value"}))

        described_class.refresh_auth(:claude, token: "new-token")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["existing_key"]).to eq("existing_value")
        expect(credentials["oauth_token"]).to eq("new-token")
      end

      context "with native claudeAiOauth shape" do
        it "updates accessToken within claudeAiOauth" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => {
              "accessToken" => "old-native-token",
              "refreshToken" => "refresh-token",
              "expiresAt" => (Time.now - 3600).to_i,
              "scopes" => ["user:read"],
              "subscriptionType" => "pro"
            }
          }))

          described_class.refresh_auth(:claude, token: "new-native-token")

          credentials = JSON.parse(File.read(credentials_path))
          expect(credentials["claudeAiOauth"]["accessToken"]).to eq("new-native-token")
          expect(credentials["claudeAiOauth"]["refreshToken"]).to eq("refresh-token")
          expect(credentials["claudeAiOauth"]["scopes"]).to eq(["user:read"])
          expect(credentials["claudeAiOauth"]).not_to have_key("expiresAt")
          # Should not create a top-level oauth_token
          expect(credentials).not_to have_key("oauth_token")
        end

        it "does not write top-level oauth_token when claudeAiOauth exists" do
          File.write(credentials_path, JSON.generate({
            "claudeAiOauth" => {
              "accessToken" => "old-token"
            }
          }))

          described_class.refresh_auth(:claude, token: "new-token")

          credentials = JSON.parse(File.read(credentials_path))
          expect(credentials).not_to have_key("oauth_token")
          expect(credentials["claudeAiOauth"]["accessToken"]).to eq("new-token")
        end
      end

      it "clears expiry metadata so refreshed tokens are not treated as expired" do
        File.write(credentials_path, JSON.generate({
          "oauth_token" => "old-token",
          "expiresAt" => (Time.now - 3600).to_i,
          "expires_at" => (Time.now - 3600).iso8601
        }))

        described_class.refresh_auth(:claude, token: "new-token")

        credentials = JSON.parse(File.read(credentials_path))
        expect(credentials["oauth_token"]).to eq("new-token")
        expect(credentials).not_to have_key("expiresAt")
        expect(credentials).not_to have_key("expires_at")

        # Verify auth_status now reports valid after refresh
        status = described_class.auth_status(:claude)
        expect(status[:valid]).to be true
      end

      it "sets restrictive file permissions on credentials file" do
        described_class.refresh_auth(:claude, token: "new-token")

        mode = File.stat(credentials_path).mode & 0o777
        expect(mode).to eq(0o600)
      end
    end

    context "for API key provider" do
      it "raises UnsupportedAuthFlowError with provider auth details" do
        expect { described_class.refresh_auth(:aider, token: "key") }
          .to raise_error(AgentHarness::UnsupportedAuthFlowError, /Provider aider uses api_key auth/)
      end

      it "raises an AgentHarness::Error subclass" do
        expect { described_class.refresh_auth(:aider, token: "key") }.to raise_error(AgentHarness::Error)
      end
    end

    context "for OAuth provider without credential refresh support" do
      it "raises UnsupportedAuthFlowError with implementation details" do
        expect { described_class.refresh_auth(:cursor, token: "key") }
          .to raise_error(AgentHarness::UnsupportedAuthFlowError, /Credential refresh is not yet implemented/)
      end
    end
  end
end
