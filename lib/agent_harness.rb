# frozen_string_literal: true

require_relative "agent_harness/version"

# AgentHarness provides a unified interface for CLI-based AI coding agents.
#
# It offers:
# - Unified interface for multiple AI coding agents (Claude Code, Cursor, Gemini CLI, etc.)
# - Full orchestration layer with provider switching, circuit breakers, and health monitoring
# - Flexible configuration via YAML, Ruby DSL, or environment variables
# - Dynamic provider registration for custom provider support
# - Token usage tracking for cost and limit calculations
#
# @example Basic usage
#   AgentHarness.send_message("Write a hello world function", provider: :claude)
#
# @example With configuration
#   AgentHarness.configure do |config|
#     config.logger = Logger.new(STDOUT)
#     config.default_provider = :cursor
#   end
#
# @example Direct provider access
#   provider = AgentHarness.provider(:claude)
#   provider.send_message(prompt: "Hello")
#
module AgentHarness
  class Error < StandardError; end

  class << self
    # Returns the global configuration instance
    # @return [Configuration] the configuration object
    def configuration
      @configuration ||= Configuration.new
    end

    # Configure AgentHarness with a block
    # @yield [Configuration] the configuration object
    # @return [void]
    def configure
      yield(configuration) if block_given?
    end

    # Reset configuration to defaults (useful for testing)
    # @return [void]
    def reset!
      @configuration = nil
      @conductor = nil
      @token_tracker = nil
      @token_usage_tracker = nil
      @dependency_updater = nil
      Skills.reset! if defined?(Skills)
    end

    # Returns the global logger
    # @return [Logger, nil] the configured logger
    def logger
      configuration.logger
    end

    # Returns the global token tracker
    # @return [TokenTracker] the token tracker instance
    def token_tracker
      @token_tracker ||= TokenTracker.new
    end

    # Returns the global token usage tracker used as a fallback when providers
    # do not expose a proactive quota API.
    # @return [TokenUsageTracker] the token usage tracker instance
    def token_usage_tracker
      @token_usage_tracker ||= TokenUsageTracker.new
    end

    # Returns the global conductor for orchestrated requests
    # @return [Orchestration::Conductor] the conductor instance
    def conductor
      @conductor ||= Orchestration::Conductor.new(config: configuration)
    end

    # Send a message using the orchestration layer
    # @param prompt [String] the prompt to send
    # @param provider [Symbol, nil] optional provider override
    # @param executor [CommandExecutor, nil] per-request executor override
    # @param options [Hash] additional options
    # @return [Response] the response from the provider
    def send_message(prompt, provider: nil, executor: nil, **options)
      conductor.send_message(prompt, provider: provider, executor: executor, **options)
    end

    # Generate embeddings for a batch of strings through a request-local RubyLLM context.
    # @return [EmbeddingResult] vectors in input order and provider-reported batch usage
    def embed(inputs:, model:, credentials:, dimensions: nil, **options)
      Embeddings.new(model: model, credentials: credentials, **options).call(inputs: inputs, dimensions: dimensions)
    end

    # Resolve a canonical extension definition by name or inline object.
    #
    # @param reference [Symbol, String, Extensions::Base]
    # @return [Extensions::Base]
    def extension(reference)
      configuration.resolve_extension(reference)
    end

    # Load one or more extensions from disk through an adapter.
    #
    # @param path [String] extension file, directory, or package root
    # @param adapter [Symbol, String, nil] optional explicit adapter
    # @return [Array<Extensions::Base>]
    def load_extensions(path, adapter: nil)
      configuration.load_extensions(path, adapter: adapter)
    end

    # Discover and register all extensions found in a directory.
    #
    # @param directory [String] directory to scan
    # @return [Array<Extensions::Base>]
    def discover_extensions(directory)
      configuration.discover_extensions(directory)
    end

    # Build a compatibility report for extensions against a provider.
    #
    # @param provider [Symbol, String, Providers::Base] target provider
    # @param extensions [Array<Symbol, String, Extensions::Base>] extension references
    # @return [Array<Extensions::CompatibilityReport>]
    def extension_compatibility(provider:, extensions:)
      provider_instance = provider.is_a?(Providers::Base) ? provider : self.provider(provider)

      Array(extensions).map do |extension_ref|
        Extensions::Compatibility.report(
          provider: provider_instance,
          extension: extension(extension_ref)
        )
      end
    end

    # Resolve a canonical sub-agent definition by name or inline payload.
    #
    # @param reference [Symbol, String, Hash, SubAgentConfig]
    # @return [SubAgentConfig]
    def sub_agent(reference)
      configuration.resolve_sub_agent(reference)
    end

    # Translate a canonical sub-agent definition into a provider-specific format.
    #
    # @param reference [Symbol, String, Hash, SubAgentConfig] sub-agent reference
    # @param provider [Symbol, String] target provider
    # @return [Hash] provider-specific sub-agent definition
    def translate_sub_agent(reference, provider:)
      SubAgentTranslator.for_provider(provider, sub_agent(reference))
    end

    # Get a provider instance
    # @param name [Symbol] the provider name
    # @return [Providers::Base] the provider instance
    def provider(name)
      conductor.provider_manager.get_provider(name)
    end

    # List all registered provider names
    #
    # @return [Array<Symbol>] canonical provider names
    def providers
      Providers::Registry.instance.all
    end

    # Look up the provider class for a given name or alias
    #
    # @param name [Symbol, String] the provider name or alias
    # @return [Class] the provider class
    # @raise [ConfigurationError] if provider not found
    def provider_class(name)
      Providers::Registry.instance.get(name)
    end

    # Build a new ProviderConfig with defaults for the given provider
    #
    # @param name [Symbol, String] the provider name
    # @param options [Hash] optional attribute overrides to merge
    # @return [ProviderConfig] a new config instance
    def build_config(name, **options)
      config = ProviderConfig.new(name)
      config.merge!(options) unless options.empty?
      config
    end

    # Get install contract metadata for a provider
    # @param name [Symbol, String] the provider name
    # @return [Hash] install contract metadata
    # @raise [ConfigurationError] if the provider does not expose an install contract
    def install_contract(name)
      Providers::Registry.instance.install_contract(name)
    end

    # Returns install metadata for a provider CLI when the provider exposes it.
    #
    # @param provider_name [Symbol, String] the provider name
    # @param version [String, nil] optional explicit CLI version override
    # @return [Hash, nil] installation metadata
    def provider_install_contract(provider_name, version: nil)
      provider_installation_contract(provider_name, **(version ? {version: version} : {}))
    end

    # Get the installation contract for a provider CLI.
    #
    # @param name [Symbol, String] the provider name
    # @param options [Hash] optional target selection (for example, `version:`)
    # @return [Hash, nil] provider installation contract for the requested target
    # @raise [ConfigurationError] if provider not found
    def provider_installation_contract(name, **options)
      Providers::Registry.instance.installation_contract(name, **options)
    end

    # Get installation metadata for a provider CLI.
    # @param provider_name [Symbol, String] the provider name
    # @param options [Hash] optional target selection (for example, `version:`)
    # @return [Hash, nil] installation contract
    # @raise [ConfigurationError] if the provider name is not registered
    def installation_contract(provider_name, **options)
      Providers::Registry.instance.installation_contract(provider_name, **options)
    end

    # Get all provider installation contracts exposed by agent-harness.
    # @return [Hash<Symbol, Hash>] installation contracts keyed by provider
    def installation_contracts
      Providers::Registry.instance.installation_contracts
    end

    # Get consolidated metadata for a provider.
    #
    # @param provider_name [Symbol, String] the provider name or alias
    # @param refresh [Boolean] when true, refresh live runtime metadata such as
    #   CLI availability instead of reusing cached values
    # @return [Hash] provider metadata
    # @raise [ConfigurationError] if the provider name is not registered
    def provider_metadata(provider_name, refresh: false)
      Providers::Registry.instance.provider_metadata(provider_name, refresh: refresh)
    end

    # Get consolidated metadata for all registered providers.
    #
    # @param refresh [Boolean] when true, refresh live runtime metadata such as
    #   CLI availability instead of reusing cached values
    # @return [Hash<Symbol, Hash>] provider metadata keyed by canonical provider
    def provider_metadata_catalog(refresh: false)
      Providers::Registry.instance.provider_metadata_catalog(refresh: refresh)
    end

    # Get smoke-test metadata for a provider CLI when the provider exposes it.
    #
    # @param provider_name [Symbol, String] the provider name
    # @return [Hash, nil] smoke-test contract
    def provider_smoke_test_contract(provider_name)
      smoke_test_contract(provider_name)
    end

    # Get smoke-test metadata for a provider CLI.
    # @param provider_name [Symbol, String] the provider name
    # @return [Hash, nil] smoke-test contract
    # @raise [ConfigurationError] if the provider name is not registered
    def smoke_test_contract(provider_name)
      # Explicitly raise if provider is not registered to match documentation
      raise ConfigurationError, "Unknown provider: #{provider_name}" unless Providers::Registry.instance.registered?(provider_name)
      Providers::Registry.instance.smoke_test_contract(provider_name)
    end

    # Get all provider smoke-test contracts exposed by agent-harness.
    # @return [Hash<Symbol, Hash>] smoke-test contracts keyed by provider
    def smoke_test_contracts
      Providers::Registry.instance.smoke_test_contracts
    end

    # Query runner/model compatibility contract.
    #
    # Returns a structured {AgentHarness::ModelCompatibility::Result}
    # describing whether the named runner can execute +model_id+ under
    # the requested runtime constraints. Downstream orchestrators should
    # consume this contract before validating tier models, selecting a
    # runner, or scheduling work — rather than inferring compatibility
    # from scattered CLI version pins, smoke-test overrides, or runtime
    # error strings.
    #
    # @param runner [Symbol, String] provider/runner name (e.g. :codex)
    # @param model_id [String, Symbol] requested model identifier
    # @param auth_mode [Symbol, nil] caller's auth mode (e.g. :api_key,
    #   :subscription)
    # @param cli_version [String, Gem::Version, nil] installed CLI
    #   version, when known
    # @return [AgentHarness::ModelCompatibility::Result]
    # @raise [ConfigurationError] if the runner is not registered
    def model_compatibility(runner:, model_id:, auth_mode: nil, cli_version: nil)
      Providers::Registry.instance.model_compatibility(
        runner,
        model_id: model_id,
        auth_mode: auth_mode,
        cli_version: cli_version
      )
    end

    # Check if authentication is valid for a provider
    # @param provider_name [Symbol] the provider name
    # @return [Boolean] true if auth is valid
    def auth_valid?(provider_name)
      Authentication.auth_valid?(provider_name)
    end

    # Get detailed authentication status for a provider
    # @param provider_name [Symbol] the provider name
    # @return [Hash] status with :valid, :expires_at, :error keys
    def auth_status(provider_name)
      Authentication.auth_status(provider_name)
    end

    # Get authentication flow capabilities for a provider
    # @param provider_name [Symbol] the provider name
    # @return [Hash] capabilities with :auth_type, :auth_url, :refresh keys
    # @raise [ProviderNotFoundError] if provider is unknown
    def auth_capabilities(provider_name)
      Authentication.auth_capabilities(provider_name)
    end

    # Check whether OAuth URL generation is supported for a provider
    # @param provider_name [Symbol] the provider name
    # @return [Boolean] true if auth_url can be called for the provider
    # @raise [ProviderNotFoundError] if provider is unknown
    def auth_url_supported?(provider_name)
      Authentication.auth_url_supported?(provider_name)
    end

    # Generate an OAuth URL for a provider
    # @param provider_name [Symbol] the provider name
    # @return [String] the OAuth authorization URL
    # @raise [UnsupportedAuthFlowError] if provider doesn't support OAuth
    def auth_url(provider_name)
      Authentication.auth_url(provider_name)
    end

    # Check whether PKCE code exchange is supported for a provider
    # @param provider_name [Symbol] the provider name
    # @return [Boolean] true if exchange_code can be called for the provider
    # @raise [ProviderNotFoundError] if provider is unknown
    def exchange_code_supported?(provider_name)
      Authentication.exchange_code_supported?(provider_name)
    end

    # Exchange an OAuth authorization code for tokens using PKCE
    # @param provider_name [Symbol] the provider name
    # @param code [String] the authorization code
    # @param code_verifier [String] the PKCE code verifier
    # @return [Hash] result with :success and :credentials keys
    # @raise [UnsupportedAuthFlowError] if provider doesn't support code exchange
    def exchange_code(provider_name, code:, code_verifier:)
      Authentication.exchange_code(provider_name, code: code, code_verifier: code_verifier)
    end

    # Check whether credential refresh is supported for a provider
    # @param provider_name [Symbol] the provider name
    # @return [Boolean] true if refresh_auth can be called for the provider
    # @raise [ProviderNotFoundError] if provider is unknown
    def refresh_auth_supported?(provider_name)
      Authentication.refresh_auth_supported?(provider_name)
    end

    # Refresh authentication credentials for a provider
    # @param provider_name [Symbol] the provider name
    # @param token [String, nil] OAuth token to store
    # @return [Hash] result with :success key
    # @raise [UnsupportedAuthFlowError] if provider doesn't support credential refresh
    def refresh_auth(provider_name, token: nil)
      Authentication.refresh_auth(provider_name, token: token)
    end

    # Check whether refresh-token exchange is supported for a provider
    # @param provider_name [Symbol] the provider name
    # @return [Boolean] true if exchange_refresh_token can be called
    # @raise [ProviderNotFoundError] if provider is unknown
    def exchange_refresh_token_supported?(provider_name)
      Authentication.exchange_refresh_token_supported?(provider_name)
    end

    # Exchange a stored refresh token for a fresh access token
    # @param provider_name [Symbol] the provider name
    # @param options [Hash] provider-specific renewal options
    # @option options [Numeric] :timeout finite network timeout in seconds (Claude: 10 by default, maximum 60)
    # @return [Hash] provider-native refreshed credential and expiry metadata
    # @raise [UnsupportedAuthFlowError] if provider doesn't support token exchange
    # @raise [AuthenticationError] if refresh material is missing or unrecoverable
    # @raise [CredentialRefreshError] for classified transient or malformed renewal failures
    def exchange_refresh_token(provider_name, **options)
      Authentication.exchange_refresh_token(provider_name, **options)
    end

    # Inspect explicitly selected native credentials without returning token material.
    # @param provider_name [Symbol] provider name
    # @param credential_path [String] absolute native credential file path
    # @return [Hash] provider-owned token-free expiry, refreshability, identity (when available), and generation
    def credential_metadata(provider_name, credential_path:)
      Authentication.credential_metadata(provider_name, credential_path: credential_path)
    end

    # Start an isolated, asynchronous Codex subscription device login.
    #
    # The returned session runs +codex login --device-auth+ in a private
    # temporary +CODEX_HOME+/+HOME+ so the operator's existing CLI
    # credentials are not touched. Callers poll +status+ until
    # +:verification_url+ and +:user_code+ are published, hand them to the
    # browser step, and recover the session from a later request in the
    # same process via {codex_device_login}.
    #
    # @option options [Numeric] :timeout bounded login deadline in seconds
    #   (default 900, maximum 900)
    # @option options [#execute, #which] :executor command executor used to
    #   invoke Codex; defaults to +AgentHarness.configuration.command_executor+
    # @option options [String] :binary Codex CLI binary name (default "codex")
    # @option options [#now] :clock clock used for expiry calculations
    # @option options [#hex] :id_generator source of the session id
    # @return [AgentHarness::Authentication::CodexDeviceLogin] session that
    #   exposes +status+/+poll+, +wait+, +credentials+, +materialize+, and
    #   +cancel!+
    # @raise [AgentHarness::AuthenticationError] when the in-memory session
    #   registry is full (+error_code: :session_limit_reached+) or when the
    #   configured executor runs commands inside a container
    #   (+error_code: :sandboxed_executor_unsupported+), because the isolated
    #   credential store is host-local
    # @raise [ArgumentError] when +:timeout+ is not a positive finite number
    #   no greater than the maximum of 900 seconds
    def start_codex_device_login(**options)
      Authentication.start_codex_device_login(**options)
    end

    # Find a previously started Codex device-login session by ID.
    #
    # The registry is in-process only, so the lookup can only recover a
    # session started in the same Ruby process (and within the in-memory
    # TTL). Unknown or expired ids raise
    # {AgentHarness::AuthenticationError} with
    # +error_code: :login_session_unknown+.
    #
    # @param id [String] the token-free session id returned by
    #   {start_codex_device_login}
    # @return [AgentHarness::Authentication::CodexDeviceLogin] the live
    #   session; use +status+/+poll+ to observe progress, +wait+ to block
    #   until the session reaches a terminal state, +credentials+ to read
    #   the native subscription credentials after success, +materialize+
    #   to write them to a caller-owned fresh store, or +cancel!+ to abort
    # @raise [AgentHarness::AuthenticationError] when +id+ is not a
    #   recognised in-process session id
    def codex_device_login(id)
      Authentication.codex_device_login(id)
    end

    # Check health of all configured providers.
    #
    # Validates each enabled provider through registration, CLI availability,
    # authentication, provider health status, and config validation checks.
    #
    # @param timeout [Integer] timeout in seconds for each check (defaults to configured value)
    # @raise [ArgumentError] if provider_runtime is supplied; runtime overrides are
    #   only supported by `check_provider` to avoid leaking one provider's execution
    #   context into every other health check
    # @return [Array<Hash>] health status for each provider
    def check_providers(timeout: nil, executor: nil, provider_runtime: nil)
      raise ArgumentError, "provider_runtime is only supported for single-provider health checks" unless provider_runtime.nil?

      options = {}
      options[:timeout] = timeout unless timeout.nil?
      options[:executor] = executor unless executor.nil?
      ProviderHealthCheck.check_all(**options)
    end

    # Check health of a single provider
    # @param provider_name [Symbol] the provider name
    # @param timeout [Integer, nil] timeout in seconds (nil lets ProviderHealthCheck apply its validated default)
    # @return [Hash] health status with :name, :status, :message, :latency_ms
    def check_provider(provider_name, timeout: nil, executor: nil, provider_runtime: nil)
      options = {}
      options[:timeout] = timeout unless timeout.nil?
      options[:executor] = executor unless executor.nil?
      options[:provider_runtime] = provider_runtime unless provider_runtime.nil?
      ProviderHealthCheck.check(provider_name, **options)
    end

    # Returns the global dependency updater for managing agent tool versions.
    #
    # The dependency updater applies a configurable cooldown period before
    # adopting new upstream releases, reducing exposure to regressions.
    #
    # @return [DependencyUpdater] the dependency updater instance
    def dependency_updater
      @dependency_updater ||= DependencyUpdater.new
    end

    # Resolve the latest eligible version for an installable provider tool,
    # applying the configured cooldown period.
    #
    # @param provider_name [Symbol, String] the provider name
    # @param bypass_cooldown [Boolean] when true, skip the cooldown check
    # @return [Hash, nil] version info with :provider, :version, :released_at,
    #   :installation_contract keys, or nil when no eligible version exists
    def resolve_latest_version(provider_name, bypass_cooldown: false)
      dependency_updater.resolve_latest_installation_contract(
        provider_name,
        bypass_cooldown: bypass_cooldown
      )
    end
  end
end

# Core components
require_relative "agent_harness/errors"
require_relative "agent_harness/extensions"
require_relative "agent_harness/skill"
require_relative "agent_harness/skills"
require_relative "agent_harness/mcp_server"
require_relative "agent_harness/mcp_config_loader"
require_relative "agent_harness/mcp_config_translator"
require_relative "agent_harness/sub_agent_config"
require_relative "agent_harness/sub_agent_file_loader"
require_relative "agent_harness/sub_agent_translator"
require_relative "agent_harness/provider_runtime"
require_relative "agent_harness/execution_preparation"
require_relative "agent_harness/configuration"
require_relative "agent_harness/command_executor"
require_relative "agent_harness/docker_command_executor"
require_relative "agent_harness/response"
require_relative "agent_harness/embedding_result"
require_relative "agent_harness/embedding_adapter"
require_relative "agent_harness/embeddings"
require_relative "agent_harness/token_tracker"
require_relative "agent_harness/token_usage_tracker"
require_relative "agent_harness/error_taxonomy"
require_relative "agent_harness/text_transport"
require_relative "agent_harness/openai_compatible_transport"
require_relative "agent_harness/conversation"
require_relative "agent_harness/api/attempt_report"
require_relative "agent_harness/api/chat_wire_codec"
require_relative "agent_harness/api/chat_transport"
require_relative "agent_harness/api/schema_response"
require_relative "agent_harness/quota_status"
require_relative "agent_harness/authentication"
require_relative "agent_harness/provider_health_check"
require_relative "agent_harness/release_registry"
require_relative "agent_harness/dependency_updater"
require_relative "agent_harness/model_compatibility"

# Provider layer
require_relative "agent_harness/providers/registry"
require_relative "agent_harness/providers/adapter"
require_relative "agent_harness/providers/token_usage_parsing"
require_relative "agent_harness/providers/rate_limit_reset_parsing"
require_relative "agent_harness/providers/base"
require_relative "agent_harness/providers/mcp_config_file_support"
require_relative "agent_harness/providers/quota_checkers"
require_relative "agent_harness/providers/anthropic"
require_relative "agent_harness/providers/aider"
require_relative "agent_harness/providers/codex"
require_relative "agent_harness/providers/cursor"
require_relative "agent_harness/providers/gemini"
require_relative "agent_harness/providers/github_copilot"
require_relative "agent_harness/providers/kilocode"
require_relative "agent_harness/providers/mistral_vibe"
require_relative "agent_harness/providers/opencode"

# Orchestration layer
require_relative "agent_harness/orchestration/circuit_breaker"
require_relative "agent_harness/orchestration/rate_limiter"
require_relative "agent_harness/orchestration/health_monitor"
require_relative "agent_harness/orchestration/metrics"
require_relative "agent_harness/orchestration/provider_manager"
require_relative "agent_harness/orchestration/conductor"
