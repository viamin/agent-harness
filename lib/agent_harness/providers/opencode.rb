# frozen_string_literal: true

require "json"
require "securerandom"
require "shellwords"
require_relative "opencode/json_event_parser"

module AgentHarness
  module Providers
    # OpenCode CLI provider
    #
    # Provides integration with the OpenCode CLI tool.
    class Opencode < Base
      CLI_PACKAGE = "opencode-ai"
      TEXT_AGENT = "agent-harness-text"
      SUPPORTED_CLI_VERSION = "1.19.6"
      SUPPORTED_CLI_REQUIREMENT = Gem::Requirement.new(">= #{SUPPORTED_CLI_VERSION}", "< 2.0.0").freeze
      INSTALL_COMMAND_PREFIX = ["npm", "install", "-g", "--ignore-scripts"].freeze
      # Allowlist of external_directory patterns auto-approved in
      # non-interactive execution. See the DEFAULT_PERMISSION_RULE comment
      # below for the rationale (precedent: #289/#282/#277/#280).
      DEFAULT_PERMISSION_EXTERNAL_DIRECTORY_PATTERNS = ["/tmp/**", "/home/agent/**"].freeze
      DEFAULT_PERMISSION_CONFIG = {
        "external_directory" => DEFAULT_PERMISSION_EXTERNAL_DIRECTORY_PATTERNS
          .to_h { |pattern| [pattern, "allow"] }
          .freeze
      }.freeze
      SUPPORTED_CLI_VERSIONS = [SUPPORTED_CLI_VERSION].freeze
      POSTINSTALL_COMMAND = [
        "set -eu",
        "raw_platform=$(uname -s)",
        "raw_arch=$(uname -m)",
        "case \"$raw_platform\" in Linux) target_platform=linux ;; Darwin) target_platform=darwin ;; *) echo \"Unsupported OpenCode platform: ${raw_platform}/${raw_arch}\" >&2; exit 1 ;; esac",
        "case \"$raw_arch\" in x86_64|amd64) target_arch=x64 ;; aarch64|arm64) target_arch=arm64 ;; *) echo \"Unsupported OpenCode architecture: ${raw_platform}/${raw_arch}\" >&2; exit 1 ;; esac",
        "postinstall_path=\"$(npm root -g)/opencode-ai/postinstall.mjs\"",
        "binary_path=\"$(npm root -g)/opencode-ai/bin/opencode.exe\"",
        "node -e 'const os = require(\"os\"); const {pathToFileURL} = require(\"url\"); const platform = process.argv[1]; const arch = process.argv[2]; const scriptPath = process.argv[3]; os.platform = () => platform; os.arch = () => arch; import(pathToFileURL(scriptPath).href);' \"$target_platform\" \"$target_arch\" \"$postinstall_path\"",
        "\"$binary_path\" --version >/dev/null"
      ].join(" && ").freeze
      VERSION_REQUIREMENT_STRINGS = SUPPORTED_CLI_REQUIREMENT.requirements
        .map { |op, ver| "#{op} #{ver}".freeze }
        .freeze
      PREFLIGHT_DIAGNOSTIC_CATEGORIES = %i[
        authentication authorization billing cancelled configuration context_length invalid_request
        invalid_response skipped success timeout transient unknown unsupported
      ].freeze
      PREFLIGHT_DIAGNOSTIC_CODES = %i[
        billing_unavailable cancelled connection_failed empty_response invalid_configuration invalid_credential
        invalid_request invalid_tool_arguments overloaded permission_denied rate_limited refusal server_error
        context_length_exceeded provider_check_succeeded service_unavailable timeout unclassified_provider_error
        unsupported_capability unsupported_runtime
      ].freeze
      SMOKE_DIAGNOSTIC_CATEGORIES = {
        auth_expired: :authentication,
        rate_limited: :transient,
        quota_exceeded: :billing
      }.freeze
      GLM_API_PROVIDERS = %w[zai zai-coding-plan zhipuai zhipuai-coding-plan].freeze
      GLM_API_KEY_ENV_VARS = %w[ZAI_API_KEY ZHIPU_API_KEY].freeze
      # Keep persisted diagnostics and derived reset timestamps within a useful troubleshooting window.
      MAX_PREFLIGHT_RETRY_AFTER_SECONDS = 7 * 24 * 60 * 60

      class << self
        def provider_name
          :opencode
        end

        def binary_name
          "opencode"
        end

        def available?
          executor = AgentHarness.configuration.command_executor
          !!executor.which(binary_name)
        end

        def provider_metadata_overrides
          {
            auth: {
              service: :openai,
              api_family: :openai_compatible
            }
          }
        end

        def firewall_requirements
          {
            domains: [
              "api.openai.com"
            ],
            ip_ranges: []
          }
        end

        def instruction_file_paths
          []
        end

        def discover_models
          return [] unless available?
          []
        end

        def installation_contract(version: SUPPORTED_CLI_VERSION)
          normalized_version = normalize_install_version(version)
          return DEFAULT_INSTALLATION_CONTRACT if normalized_version == SUPPORTED_CLI_VERSION

          build_installation_contract(normalized_version)
        end

        def install_command(version: SUPPORTED_CLI_VERSION)
          installation_contract(version: version)[:install_command]
        end

        def smoke_test_contract
          Base::DEFAULT_SMOKE_TEST_CONTRACT
        end

        private

        def build_installation_contract(version)
          package = "#{CLI_PACKAGE}@#{version}".freeze
          install_command = (INSTALL_COMMAND_PREFIX + [package]).freeze

          contract = {
            source: :npm,
            package: package,
            package_name: CLI_PACKAGE,
            version: version,
            version_requirement: VERSION_REQUIREMENT_STRINGS,
            binary_name: binary_name,
            install_command_prefix: INSTALL_COMMAND_PREFIX,
            install_command: install_command,
            requires_postinstall: true,
            postinstall_command: POSTINSTALL_COMMAND,
            supported_versions: SUPPORTED_CLI_VERSIONS
          }

          contract.each_value do |value|
            value.freeze if value.is_a?(String)
          end
          contract.freeze
        end

        def normalize_install_version(version)
          raise ArgumentError, unsupported_version_message(version) unless version.is_a?(String) && !version.strip.empty?

          normalized_version = version.strip
          parsed_version = begin
            Gem::Version.new(normalized_version)
          rescue ArgumentError
            raise ArgumentError, unsupported_version_message(version)
          end
          return normalized_version if SUPPORTED_CLI_REQUIREMENT.satisfied_by?(parsed_version)

          raise ArgumentError, unsupported_version_message(version)
        end

        def unsupported_version_message(version)
          "Unsupported OpenCode CLI version #{version.inspect}; " \
            "supported versions must satisfy #{SUPPORTED_CLI_REQUIREMENT}"
        end
      end

      DEFAULT_INSTALLATION_CONTRACT = build_installation_contract(SUPPORTED_CLI_VERSION)

      # OpenCode's stock default only allowlists `external_directory` access to
      # `/tmp/opencode/*`, but its own sub-agent delegation pattern (e.g. the
      # Explore-Agent used to summarize large diffs/outputs) writes scratch
      # files to other `/tmp/*` paths. In non-interactive execution there is no
      # human to approve the resulting permission prompt, so dedicated
      # read/write/edit tool calls targeting paths outside the project dir are
      # auto-rejected and the agent silently loses access to its own scratch
      # output (or its own config/data files) and never completes the task.
      #
      # This default rule broadens the allowlist (see
      # DEFAULT_PERMISSION_EXTERNAL_DIRECTORY_PATTERNS) to all of `/tmp` (so
      # the agent can read back files it or its sub-agents wrote there) and to
      # the full agent home directory (so the agent can inspect/maintain its
      # own config, cache, and data files such as ~/.config/opencode,
      # ~/.local/share/opencode, ~/.cache). The container is already isolated
      # (Docker, non-root user) and the agent runs with --auto which approves
      # everything inside the project dir. See #289 (precedent: #282/#277/#280).
      DEFAULT_PERMISSION_RULE = {
        "external_directory" => DEFAULT_PERMISSION_EXTERNAL_DIRECTORY_PATTERNS
          .to_h { |pattern| [pattern, "allow"] }
          .freeze
      }.freeze
      # Unattended runs inside an externally sandboxed host approve every
      # tool, including paths outside the project directory, because no human
      # can answer the resulting permission prompt.
      UNATTENDED_PERMISSION_CONFIG = {"*" => "allow"}.freeze

      def initialize(preflight_transport: Api::ChatTransport.new, **options)
        super(**options)
        @preflight_transport = preflight_transport
      end

      def name
        "opencode"
      end

      def display_name
        "OpenCode CLI"
      end

      def configuration_schema
        {
          fields: [],
          auth_modes: [:api_key],
          openai_compatible: true
        }
      end

      def capabilities
        {
          streaming: false,
          file_upload: false,
          vision: false,
          tool_use: false,
          json_mode: false,
          mcp: false,
          dangerous_mode: !!config.externally_sandboxed,
          privacy_routing: {
            provider: "openrouter",
            policies: {zdr: [true], data_collection: ["deny"]}
          }
        }
      end

      def supports_activity_heartbeat?
        true
      end

      def heartbeat_integration(heartbeat_file_path:)
        unless heartbeat_file_path.is_a?(String) && !heartbeat_file_path.strip.empty?
          raise ArgumentError, "heartbeat_file_path must be a non-empty String"
        end
        unless heartbeat_file_path.start_with?("/")
          raise ArgumentError, "heartbeat_file_path must be an absolute path (got #{heartbeat_file_path.inspect})"
        end

        hook_script = heartbeat_hook_script(heartbeat_file_path)
        config_payload = merge_heartbeat_hooks(hook_script)

        preparation = ExecutionPreparation.new(
          file_writes: [
            {
              path: heartbeat_hook_config_path,
              content: serialize_opencode_config(config_payload),
              mode: 0o600
            }
          ]
        )

        {
          supported: true,
          env: {"OPENCODE_HEARTBEAT_FILE" => heartbeat_file_path},
          preparation: preparation,
          granularity: :tool_call
        }
      end

      def supports_tool_control?
        true
      end

      def error_patterns
        COMMON_ERROR_PATTERNS
      end

      def execution_semantics
        {
          prompt_delivery: :stdin,
          # CLI JSON event transport (`opencode run --format json`), distinct
          # from the provider's structured-answer capability (#capabilities
          # json_mode): the CLI emits structured events on stdout while the
          # underlying model API contract is unchanged.
          output_format: :json,
          sandbox_aware: false,
          uses_subcommand: true,
          non_interactive_flag: nil,
          legitimate_exit_codes: [0],
          stderr_is_diagnostic: true,
          parses_rate_limit_reset: true
        }
      end

      # OpenCode can silently retry provider failures until the CLI smoke
      # timeout. Probe the effective direct upstream once so callers receive a
      # structured provider state without parsing CLI output.
      def preflight_check(env:, timeout: 10, provider_runtime: nil)
        runtime = ProviderRuntime.wrap(provider_runtime)
        return skipped_preflight unless provider_preflight?(runtime)

        result = @preflight_transport.call(preflight_request(runtime, env, timeout))
        return successful_preflight if result[:status] == :succeeded

        preflight_failure(runtime, result[:error])
      rescue ArgumentError => e
        {
          healthy: false,
          preflight: :performed,
          reason: e.message,
          error_category: :configuration,
          diagnostics: {
            category: :configuration,
            code: :invalid_configuration,
            status: :failed,
            retryable: false,
            operation: :chat,
            stage: :request_validation
          }
        }
      end

      def smoke_test(timeout: nil, provider_runtime: nil)
        result = super
        result.merge(
          message: safe_smoke_message(result),
          output: nil,
          diagnostics: cli_smoke_diagnostics(result)
        )
      end

      protected

      # Parses the JSONL event envelope written by `opencode run --format
      # json`. Assistant text comes from `text` events; usage is summed per
      # deduplicated `step_finish` part (a re-emitted terminal aggregate
      # counts once); structured `error` events and nonzero-exit stream
      # errors are preserved. Usage stays unknown (nil) when no step
      # reports tokens.
      def parse_response(result, duration:)
        legitimate = execution_semantics[:legitimate_exit_codes] || [0]
        parsed = JsonEventParser.parse(result.stdout)

        Response.new(
          output: assistant_output(result, parsed),
          exit_code: result.exit_code,
          duration: duration,
          provider: self.class.provider_name,
          model: @config.model,
          tokens: parsed.tokens,
          error: response_error(result, parsed, legitimate),
          metadata: response_metadata(parsed, legitimate)
        )
      end

      def build_command(_prompt, options)
        cmd = [self.class.installation_contract[:binary_name], "run", "--format", "json"]

        runtime = options[:provider_runtime]
        if runtime
          cmd += runtime.flags unless runtime.flags.empty?
        end

        if options[:tools] == :none
          validate_text_runtime_flags!(runtime)
          # Avoid merging permissions from an ambient agent or legacy mode with this name.
          options[:opencode_text_agent] = "#{TEXT_AGENT}-#{SecureRandom.hex(16)}"
          cmd += ["--agent", options.fetch(:opencode_text_agent), "--title", "Agent Harness text request"]
        end

        cmd
      end

      def prompt_stdin_data(prompt, _options)
        prompt
      end

      def build_env(options)
        env = super
        runtime = options[:provider_runtime]
        env["OPENAI_BASE_URL"] = runtime.base_url if runtime&.base_url
        if options[:tools] == :none
          env["OPENCODE_DISABLE_PROJECT_CONFIG"] = "true"
          env["OPENCODE_CONFIG_CONTENT"] = serialize_opencode_config(execution_config(options))
          env["OPENCODE_PERMISSION"] = nil
        elsif sandboxed_unattended?(options)
          env["OPENCODE_DISABLE_PROJECT_CONFIG"] = "true"
          env["OPENCODE_PERMISSION"] = JSON.generate(unattended_permission(options))
        end
        env
      end

      def build_execution_preparation(options)
        runtime = options[:provider_runtime]
        text_only = options[:tools] == :none
        return nil unless runtime || text_only

        config_payload = execution_config(options)
        return nil unless config_payload

        ExecutionPreparation.new(
          file_writes: [
            {
              path: opencode_config_path(runtime),
              content: serialize_opencode_config(config_payload),
              mode: 0o600
            }
          ]
        )
      end

      def validate_text_runtime_flags!(runtime)
        forbidden = %w[--agent --title --attach --command --continue --session --fork --mini --]
        return unless runtime&.flags&.any? do |flag|
          forbidden.include?(flag.split("=", 2).first) ||
            (flag.match?(/\A-[^-]/) && !flag.start_with?("-m"))
        end

        raise ConfigurationError, "OpenCode tools: :none requires a fresh local text session without command or session overrides"
      end

      def execution_config(options)
        runtime = options[:provider_runtime]
        payload = runtime ? opencode_config_payload(runtime) : {}
        payload.delete("permission") if sandboxed_unattended?(options)
        apply_text_request_config!(payload, options.fetch(:opencode_text_agent)) if options[:tools] == :none
        payload
      end

      def unattended_permission(options)
        runtime = options[:provider_runtime]
        return UNATTENDED_PERMISSION_CONFIG unless runtime

        # A null caller permission counts as absent, matching the ordinary
        # config path where `permission ||= default` replaces it.
        configured = stringify_keys(runtime_config_extras(runtime))["permission"]
        configured || UNATTENDED_PERMISSION_CONFIG
      end

      def sandboxed_unattended?(options)
        options[:dangerous_mode] && config.externally_sandboxed
      end

      def apply_text_request_config!(payload, agent_name)
        payload["permission"] = {"*" => "deny"}
        agents = payload["agent"] ||= {}
        raise ConfigurationError, "OpenCode agent configuration must be an object" unless agents.is_a?(Hash)

        agents[agent_name] = {
          "mode" => "primary", "description" => "Text-only response",
          "prompt" => "Respond directly to the supplied prompt using only the provided information. Do not use tools.",
          "permission" => {"*" => "deny"}, "tools" => {"*" => false}
        }
      end

      def default_timeout
        300
      end

      private

      # The assistant text when the CLI wrote a JSON event envelope, the raw
      # stdout otherwise (the CLI also runs without --format json).
      def assistant_output(result, parsed)
        return parsed.text unless parsed.text.nil?

        parsed.envelope ? "" : result.stdout
      end

      def response_error(result, parsed, legitimate)
        errors = parsed.errors.dup
        errors << stream_error(result, errors.any?) unless legitimate.include?(result.exit_code)
        messages = errors.compact
        messages.empty? ? nil : messages.join("\n")
      end

      def stream_error(result, events_present)
        # With structured event errors already captured, stdout only repeats
        # the event envelope; keep stderr as the additional stream context.
        streams = events_present ? [result.stderr] : [result.stderr, result.stdout]
        combined = streams.map { |stream| stream.to_s.strip }.reject(&:empty?)
        combined.empty? ? nil : combined.join("\n")
      end

      def response_metadata(parsed, legitimate)
        metadata = {legitimate_exit_codes: legitimate}
        metadata[:session_id] = parsed.session_id if parsed.session_id
        # The number of steps the CLI reported as finished.
        metadata[:num_turns] = parsed.num_turns if parsed.num_turns&.positive?
        merge_usage_metadata(metadata, parsed.usage)
      end

      def merge_usage_metadata(metadata, usage)
        return metadata unless usage

        metadata[:cache_read_tokens] = usage[:cache_read]
        metadata[:cache_write_tokens] = usage[:cache_write]
        metadata[:reasoning_tokens] = usage[:reasoning]
        metadata
      end

      def minimax_preflight?(runtime)
        runtime && runtime.api_provider.to_s.casecmp?("minimax")
      end

      def glm_preflight?(runtime)
        runtime && GLM_API_PROVIDERS.any? { |provider| runtime.api_provider.to_s.casecmp?(provider) }
      end

      def provider_preflight?(runtime)
        minimax_preflight?(runtime) || glm_preflight?(runtime)
      end

      def preflight_request(runtime, env, timeout)
        {
          request_id: "opencode-provider-preflight",
          operation: :chat,
          candidates: [preflight_candidate(runtime, env)],
          messages: [{role: :user, content: [{type: :text, text: "Reply with exactly OK."}]}],
          tools: [],
          max_output_tokens: 8,
          timeout: {read_seconds: timeout},
          retry: {max_attempts: 1}
        }
      end

      def preflight_candidate(runtime, env)
        return minimax_candidate(runtime, env) if minimax_preflight?(runtime)

        glm_candidate(runtime, env)
      end

      def minimax_candidate(runtime, env)
        endpoint = runtime.chat_base_url || runtime.base_url
        model = runtime.chat_model || runtime.model
        api_key = runtime.chat_api_key || env["MINIMAX_API_KEY"] || env["ANTHROPIC_API_KEY"]
        raise ArgumentError, "MiniMax preflight requires an API endpoint" if endpoint.to_s.empty?
        raise ArgumentError, "MiniMax preflight requires a model" if model.to_s.empty?
        raise ArgumentError, "MiniMax preflight requires an API credential" if api_key.to_s.empty?

        {
          provider: :anthropic, protocol: :messages, authentication_mode: :api_key,
          model: model, endpoint: endpoint, credentials: {api_key: api_key}
        }
      end

      def glm_candidate(runtime, env)
        endpoint = runtime.chat_base_url || runtime.base_url
        model = runtime.chat_model || runtime.model
        api_key = runtime.chat_api_key || GLM_API_KEY_ENV_VARS.filter_map { |name| env[name] }.find { |value| !value.empty? }
        raise ArgumentError, "GLM preflight requires an API endpoint" if endpoint.to_s.empty?
        raise ArgumentError, "GLM preflight requires a model" if model.to_s.empty?
        raise ArgumentError, "GLM preflight requires an API credential" if api_key.to_s.empty?

        {
          provider: :openai, protocol: :chat_completions, authentication_mode: :api_key,
          model: api_model(runtime.api_provider, model), endpoint: endpoint, credentials: {api_key: api_key}
        }
      end

      def api_model(provider_name, model)
        model.sub(/\A#{Regexp.escape(provider_name.to_s)}\//i, "")
      end

      def skipped_preflight
        {
          healthy: true,
          preflight: :skipped,
          diagnostics: {category: :skipped, code: :unsupported_runtime, status: :skipped,
                        retryable: false, operation: :chat, stage: :provider_selection}
        }
      end

      def successful_preflight
        {
          healthy: true,
          preflight: :performed,
          diagnostics: {category: :success, code: :provider_check_succeeded, status: :succeeded,
                        retryable: false, operation: :chat, stage: :provider_request}
        }
      end

      def preflight_failure(runtime, error)
        return minimax_rate_limit_failure(error) if minimax_preflight?(runtime) && error&.dig(:code)&.to_sym == :rate_limited

        diagnostics = preflight_diagnostics(error)
        limit_type = preflight_limit_type(runtime, diagnostics)
        diagnostics[:limit_type] = limit_type if limit_type
        {
          healthy: false,
          preflight: :performed,
          reason: "#{preflight_provider_name(runtime)} preflight request failed",
          error_category: diagnostics[:category],
          diagnostics: diagnostics
        }
      end

      def preflight_provider_name(runtime)
        minimax_preflight?(runtime) ? "MiniMax" : "GLM"
      end

      def preflight_limit_type(runtime, diagnostics)
        return :subscription if runtime.api_provider.to_s.match?(/coding-plan\z/i) && diagnostics[:code] == :rate_limited
        :metered_credits if diagnostics[:category] == :billing && diagnostics[:code] == :billing_unavailable
      end

      def minimax_rate_limit_failure(error)
        diagnostics = preflight_diagnostics(error)
        result = {
          healthy: false,
          preflight: :performed,
          reason: "MiniMax Token Plan rate limit reached",
          error_category: :rate_limited,
          diagnostics: diagnostics
        }
        retry_after = diagnostics[:retry_after_seconds]
        result[:reset_at] = Time.now.utc + retry_after if retry_after
        result
      end

      def preflight_diagnostics(error)
        error ||= {}
        category = allowlisted_preflight_value(error[:category], PREFLIGHT_DIAGNOSTIC_CATEGORIES, :unknown)
        code = allowlisted_preflight_value(error[:code], PREFLIGHT_DIAGNOSTIC_CODES, :unclassified_provider_error)
        diagnostics = {category: category, code: code, status: :failed}
        diagnostics[:http_status] = error[:http_status] if error[:http_status].is_a?(Integer) && error[:http_status].between?(100, 599)
        diagnostics[:retryable] = error[:retryable] if [true, false].include?(error[:retryable])
        retry_after = Float(error[:retry_after_seconds], exception: false)
        if retry_after&.finite? && retry_after.between?(0, MAX_PREFLIGHT_RETRY_AFTER_SECONDS)
          diagnostics[:retry_after_seconds] = retry_after
        end
        diagnostics[:operation] = :chat
        diagnostics[:stage] = :provider_request
        diagnostics
      end

      def cli_smoke_diagnostics(result)
        success = result[:ok] == true
        category = success ? :success : smoke_diagnostic_category(result[:error_category])
        code = success ? :provider_check_succeeded : smoke_failure_code(result[:error_category])
        {
          category: category,
          code: code,
          status: success ? :succeeded : :failed,
          retryable: !success && %i[timeout transient rate_limited].include?(result[:error_category]&.to_sym),
          operation: :cli_smoke,
          stage: :cli_execution,
          output_received: !result[:output].to_s.empty?
        }
      end

      def smoke_diagnostic_category(category)
        normalized = category.to_sym if category.is_a?(String) || category.is_a?(Symbol)
        normalized = SMOKE_DIAGNOSTIC_CATEGORIES.fetch(normalized, normalized)
        allowlisted_preflight_value(normalized, PREFLIGHT_DIAGNOSTIC_CATEGORIES, :unknown)
      end

      def smoke_failure_code(category)
        {
          timeout: :timeout,
          auth_expired: :invalid_credential,
          authentication: :invalid_credential,
          rate_limited: :rate_limited,
          quota_exceeded: :billing_unavailable
        }.fetch(category&.to_sym, :unclassified_provider_error)
      end

      def safe_smoke_message(result)
        return "OpenCode CLI smoke succeeded" if result[:ok]

        {
          timeout: "OpenCode CLI smoke timed out",
          auth_expired: "OpenCode CLI smoke authentication failed",
          authentication: "OpenCode CLI smoke authentication failed",
          rate_limited: "OpenCode CLI smoke was rate limited",
          quota_exceeded: "OpenCode CLI smoke quota was exhausted"
        }.fetch(result[:error_category]&.to_sym, "OpenCode CLI smoke failed")
      end

      def allowlisted_preflight_value(value, allowed, fallback)
        normalized = value.to_sym if value.is_a?(String) || value.is_a?(Symbol)
        allowed.include?(normalized) ? normalized : fallback
      end

      def opencode_config_payload(runtime)
        payload = stringify_keys(runtime_config_extras(runtime))
        apply_openrouter_privacy_routing!(payload, runtime)
        payload["permission"] ||= DEFAULT_PERMISSION_CONFIG
        payload["model"] = runtime.model if runtime.model
        payload["baseURL"] = runtime.base_url if runtime.base_url
        apply_default_external_directory_permission(payload)
        payload.empty? ? nil : payload
      end

      def runtime_config_extras(runtime)
        metadata = runtime.metadata
        config_extras = metadata[:config] || metadata["config"] || {}
        unless config_extras.is_a?(Hash)
          raise ArgumentError, "OpenCode runtime metadata config must be a Hash of provider-specific extras (got #{config_extras.class})"
        end

        config_extras
      end

      def apply_openrouter_privacy_routing!(payload, runtime)
        legacy_policy = extract_legacy_openrouter_privacy!(payload)
        policy = runtime.privacy_routing || legacy_policy
        return unless policy

        validate_matching_privacy_policies!(runtime.privacy_routing, legacy_policy)
        validate_openrouter_privacy_route!(runtime)
        validate_openrouter_privacy_policy!(policy)
        materialize_openrouter_privacy!(payload)
      end

      def validate_matching_privacy_policies!(runtime_policy, legacy_policy)
        return unless runtime_policy && legacy_policy
        return if stringify_keys(runtime_policy) == stringify_keys(legacy_policy)

        raise ConfigurationError, "Conflicting OpenCode OpenRouter privacy routing policies"
      end

      def extract_legacy_openrouter_privacy!(payload)
        entry = payload.dig("provider", "openrouter")
        return unless entry.is_a?(Hash)

        keys = %w[zdr data_collection]
        return unless keys.any? { |key| entry.key?(key) }

        keys.to_h { |key| [key, entry.delete(key)] }
      end

      def validate_openrouter_privacy_route!(runtime)
        supported = runtime.api_provider.to_s.casecmp?("openrouter") &&
          runtime.model.to_s.start_with?("openrouter/")
        return if supported

        raise ConfigurationError, "OpenCode privacy routing is only supported for OpenRouter models"
      end

      def validate_openrouter_privacy_policy!(policy)
        return if stringify_keys(policy) == {"zdr" => true, "data_collection" => "deny"}

        raise ConfigurationError, "Unsupported OpenCode OpenRouter privacy routing policy"
      end

      def materialize_openrouter_privacy!(payload)
        providers = payload["provider"] ||= {}
        openrouter = providers["openrouter"] ||= {}
        options = openrouter["options"] ||= {}
        extra_body = options["extraBody"] ||= {}
        routing = extra_body["provider"] ||= {}
        required = {"zdr" => true, "data_collection" => "deny"}
        unless routing.merge(required) == required.merge(routing)
          raise ConfigurationError, "OpenCode OpenRouter privacy routing conflicts with provider options"
        end

        routing.merge!(required)
      end

      def apply_default_external_directory_permission(payload)
        # Respect any caller-supplied `permission` block verbatim: if a caller
        # takes responsibility for permission config, we do not override it.
        return if payload.key?("permission")

        payload["permission"] = deep_dup(DEFAULT_PERMISSION_RULE)
      end

      def opencode_config_path(_runtime)
        "~/.config/opencode/opencode.json"
      end

      def serialize_opencode_config(payload)
        JSON.pretty_generate(payload)
      end

      def heartbeat_hook_script(heartbeat_file_path)
        "touch #{Shellwords.escape(heartbeat_file_path)}"
      end

      def heartbeat_hook_config_path
        "~/.config/opencode/hooks.json"
      end

      def merge_heartbeat_hooks(hook_script)
        existing = load_existing_hooks_config(heartbeat_hook_config_path)
        hooks = existing.fetch("hooks", {})
        on_activity = hooks.fetch("on_activity", [])
        on_activity = on_activity.dup
        on_activity << {"command" => hook_script}
        existing.merge("hooks" => hooks.merge("on_activity" => on_activity))
      end

      def load_existing_hooks_config(path)
        expanded = File.expand_path(path)
        return {} unless File.exist?(expanded)

        JSON.parse(File.read(expanded))
      rescue JSON::ParserError
        {}
      end

      def stringify_keys(hash)
        hash.each_with_object({}) do |(key, value), result|
          result[key.to_s] = case value
          when Hash then stringify_keys(value)
          when Array then value.map { |entry| entry.is_a?(Hash) ? stringify_keys(entry) : entry }
          else value
          end
        end
      end
    end
  end
end
