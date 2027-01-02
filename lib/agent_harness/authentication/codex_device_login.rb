# frozen_string_literal: true

require "base64"
require "digest"
require "fileutils"
require "json"
require "securerandom"
require "tempfile"
require "tmpdir"
require "uri"

module AgentHarness
  module Authentication
    # Provider-owned, asynchronous device login for a fresh Codex CLI store.
    class CodexDeviceLogin
      DEFAULT_TIMEOUT = 900
      MAX_TIMEOUT = 900
      REGISTRY_TTL = MAX_TIMEOUT + 60
      MAX_SESSIONS = 100
      STATES = %i[pending success denied expired cancelled failed].freeze
      DEVICE_URL = %r{https://[^\s]+/codex/device}
      DEVICE_CODE = /\b[A-Z0-9]{4,}(?:-[A-Z0-9]{4,})+\b/
      ANSI_ESCAPE = /\e\[[0-9;?]*[ -\/]*[@-~]/
      CLI_VERSION = /(\d+\.\d+\.\d+)/

      attr_reader :id

      def self.start(**options)
        session = new(**options)
        registry_mutex.synchronize do
          cleanup_registry
          evict_terminal_sessions if registry.length >= MAX_SESSIONS
          if registry.length >= MAX_SESSIONS
            raise AuthenticationError.new("Codex device login session limit reached", provider: :codex,
              error_code: :session_limit_reached)
          end
          registry[session.id] = [session, Process.clock_gettime(Process::CLOCK_MONOTONIC)]
        end
        session.start
      end

      def self.find(id)
        raise unknown_session_error unless id.is_a?(String) && !id.empty?

        registry_mutex.synchronize do
          cleanup_registry
          registry.fetch(id) { raise unknown_session_error }.first
        end
      end

      def initialize(executor: nil, binary: "codex", timeout: DEFAULT_TIMEOUT,
        clock: Time, id_generator: SecureRandom)
        @executor = executor || AgentHarness.configuration.command_executor
        reject_sandboxed_executor!
        @binary = binary
        @timeout = validate_timeout(timeout)
        @clock = clock
        @id_generator = id_generator
        @id = @id_generator.hex(16)
        @mutex = Mutex.new
        @state = :pending
        @status = {id: @id, state: @state}
        @cancelled = false
      end

      def start
        @thread = Thread.new { run }
        self
      end

      def status
        @mutex.synchronize { @status.dup }
      end

      def state
        status.fetch(:state)
      end

      def verification_url
        status[:verification_url]
      end

      def user_code
        status[:user_code]
      end

      alias_method :poll, :status

      def cancel!
        @mutex.synchronize do
          return false unless @state == :pending

          @cancelled = true
          @status = safe_status(:cancelled)
          true
        end
      end

      def wait
        @thread&.join
        self
      end

      # The only public method that returns native token material.
      def credentials
        @mutex.synchronize do
          unless @state == :success
            raise AuthenticationError.new("Codex device login is not complete", provider: :codex,
              error_code: :login_not_complete)
          end

          deep_copy(@credentials)
        end
      end

      # Materialize the secret-bearing result into a caller-selected fresh store.
      def materialize(path)
        validate_path(path)
        native = credentials.fetch(:credentials)
        directory = File.dirname(path)
        FileUtils.mkdir_p(directory, mode: 0o700)
        temporary = Tempfile.new(".auth", directory)
        begin
          temporary.write(JSON.pretty_generate(native))
          temporary.close
          File.chmod(0o600, temporary.path)
          File.rename(temporary.path, path)
        ensure
          temporary.close!
        end
        path
      rescue IOError, SystemCallError
        raise AuthenticationError.new("Codex credentials could not be materialized", provider: :codex,
          error_code: :materialization_failed)
      end

      private

      def run
        store = Dir.mktmpdir("agent-harness-codex-login-")
        FileUtils.chmod(0o700, store)
        result = execute_login(store)
        finish(result, store)
      rescue TimeoutError
        finish_failure(:expired, :login_expired)
      rescue
        finish_failure(:failed, :login_failed)
      ensure
        FileUtils.remove_entry_secure(store) if store && File.exist?(store)
      end

      def execute_login(store)
        return [:cancelled] if cancelled?
        return [:failed, :unsupported_cli] unless ensure_supported_cli!
        return [:cancelled] if cancelled?
        output = +""
        result = @executor.execute([@binary, "login", "--device-auth"], timeout: @timeout,
          env: isolated_environment(store),
          on_stdout_chunk: ->(chunk) { capture_output(output, chunk) },
          on_stderr_chunk: ->(chunk) { capture_output(output, chunk) },
          cancellation: -> { cancelled? })
        return [:cancelled] if cancelled?
        return classify_failure("#{output}#{result.stderr}", result) unless result.success?

        read_credentials(store)
      rescue Errno::ENOENT
        [:failed, :unsupported_cli]
      rescue CancelledError
        [:cancelled]
      end

      # The device-auth prompt and auth.json shape are stable across the
      # provider's supported CLI range, so the gate is derived from the
      # provider's single SUPPORTED_CLI_REQUIREMENT oracle rather than a
      # second version constant that could drift from the installed pin.
      def ensure_supported_cli!
        if @executor.respond_to?(:which) && @executor.which(@binary).nil?
          return false
        end
        result = @executor.execute([@binary, "--version"], timeout: [@timeout, 10].min)
        return false unless result.success?

        version = parse_cli_version(result)
        version && cli_version_requirement.satisfied_by?(version)
      end

      def parse_cli_version(result)
        version_string = [result.stdout, result.stderr].join("\n")[CLI_VERSION, 1]
        return nil unless version_string

        Gem::Version.new(version_string)
      rescue ArgumentError
        nil
      end

      def cli_version_requirement
        AgentHarness::Providers::Codex::SUPPORTED_CLI_REQUIREMENT
      end

      def read_credentials(store)
        path = File.join(store, "auth.json")
        raise AuthenticationError, "missing credentials" unless File.file?(path)

        document = JSON.parse(File.binread(path))
        return [:failed, :malformed_credentials] unless document.is_a?(Hash)

        if document["OPENAI_API_KEY"] || document["auth_mode"] == "api_key"
          return [:failed, :api_key_credentials]
        end
        validate_native!(document)
        metadata = CodexCredentialRecovery.metadata(credential_path: path)
        [:success, {credentials: document, metadata: metadata.except(:generation)}]
      rescue JSON::ParserError, TypeError
        [:failed, :malformed_credentials]
      rescue AuthenticationError
        [:failed, :unusable_credentials]
      end

      def validate_native!(document)
        raise AuthenticationError unless document.is_a?(Hash)

        tokens = document["tokens"]
        unless [nil, "chatgpt"].include?(document["auth_mode"]) &&
            document["OPENAI_API_KEY"].nil? && tokens.is_a?(Hash)
          raise AuthenticationError, "not subscription credentials"
        end
        raise AuthenticationError unless present?(tokens["account_id"])
        raise AuthenticationError unless present?(tokens["access_token"]) && present?(tokens["refresh_token"])
        claims = jwt_claims(tokens["access_token"])
        auth = claims["https://api.openai.com/auth"]
        raise AuthenticationError unless auth.is_a?(Hash) && auth["chatgpt_account_id"] == tokens["account_id"]
        raise AuthenticationError unless auth_expiry(claims["exp"]) > @clock.now
      end

      def jwt_claims(token)
        parts = token.to_s.split(".")
        raise AuthenticationError unless parts.length == 3
        JSON.parse(Base64.urlsafe_decode64(parts[1].ljust((parts[1].length + 3) / 4 * 4, "=")))
      rescue ArgumentError, JSON::ParserError
        raise AuthenticationError
      end

      def auth_expiry(value)
        raise AuthenticationError unless value.is_a?(Numeric) && value.finite?

        Time.at(value).utc
      rescue RangeError
        raise AuthenticationError
      end

      # The real CLI never prints "denied": the token poll treats 403/404 as
      # pending, reports its 15-minute window as "device auth timed out", and
      # surfaces every other provider rejection as "device auth failed with
      # status {status}" without the response body. That message is therefore
      # classified as a denial, and the timeout as an expiration.
      def classify_failure(output, result)
        text = strip_ansi(output).downcase
        return [:denied, :device_auth_denied] if device_auth_denial?(text)
        return [:expired, :login_expired] if text.include?("device auth timed out")
        return [:failed, :device_auth_disabled] if text.include?("chatgpt login is disabled") ||
          text.include?("not enabled") || text.include?("unknown argument")

        code = (result.exit_code == 127) ? :unsupported_cli : :device_auth_failed
        [:failed, code]
      end

      def device_auth_denial?(text)
        text.include?("denied") || text.include?("cancelled") ||
          text.include?("device auth failed with status")
      end

      def reject_sandboxed_executor!
        return unless @executor.is_a?(AgentHarness::DockerCommandExecutor)

        raise AuthenticationError.new(
          "Codex device login requires a host-local executor: a container executor writes the isolated " \
          "credentials inside the container, where this session cannot read them back",
          provider: :codex, error_code: :sandboxed_executor_unsupported
        )
      end

      def publish_device_code(output)
        text = strip_ansi(output)
        url = provider_device_url(text)
        code = text.scan(DEVICE_CODE).last
        return unless url && code

        @mutex.synchronize do
          return unless @state == :pending

          @status = @status.merge(verification_url: url, user_code: code,
            expires_at: (@clock.now + @timeout).utc)
        end
        output.clear
      end

      def provider_device_url(output)
        candidate = output[DEVICE_URL]
        return unless candidate

        uri = URI.parse(candidate)
        return unless uri.scheme == "https" && uri.host == "auth.openai.com" &&
          uri.port == 443 && uri.path == "/codex/device" && uri.user.nil? && uri.password.nil?

        candidate
      rescue URI::InvalidURIError
        nil
      end

      def capture_output(output, chunk)
        output << chunk.to_s
        publish_device_code(output)
      end

      def strip_ansi(text)
        text.gsub(ANSI_ESCAPE, "")
      end

      def finish(result, _store)
        state, payload = result
        return finish_failure(:cancelled) if state == :cancelled
        @mutex.synchronize do
          return if @state != :pending

          if state == :success
            @credentials = payload
            @state = :success
            @status = @status.merge(state: :success, metadata: payload[:metadata])
          else
            @state = state
            @status = safe_status(state, payload)
          end
        end
      end

      def finish_failure(state, code = nil)
        @mutex.synchronize do
          return if @state != :pending

          @state = state
          @status = safe_status(state, code)
        end
      end

      def safe_status(state, code = nil)
        {id: @id, state: state, error_code: code}.compact
      end

      def isolated_environment(store)
        {"CODEX_HOME" => store, "HOME" => store, "OPENAI_API_KEY" => nil, "CODEX_API_KEY" => nil,
         "CODEX_ACCESS_TOKEN" => nil}
      end

      def cancelled?
        @mutex.synchronize { @cancelled }
      end

      def validate_timeout(value)
        raise ArgumentError, "timeout must be positive and at most #{MAX_TIMEOUT} seconds" unless
          value.is_a?(Numeric) && value.finite? && value.positive? && value <= MAX_TIMEOUT

        value
      end

      def validate_path(path)
        raise ArgumentError, "path must be an absolute path" unless path.is_a?(String) && path.start_with?("/")
      end

      def present?(value) = value.is_a?(String) && !value.strip.empty?
      def deep_copy(value) = Marshal.load(Marshal.dump(value))

      class << self
        private

        def registry
          @registry ||= {}
        end

        def unknown_session_error
          AuthenticationError.new("Codex device login session is unknown", provider: :codex,
            error_code: :login_session_unknown)
        end

        def registry_mutex
          @registry_mutex ||= Mutex.new
        end

        def cleanup_registry
          now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          registry.delete_if { |_id, (_session, created_at)| now - created_at > REGISTRY_TTL }
        end

        def evict_terminal_sessions
          registry.delete_if { |_id, (session, _created_at)| session.state != :pending }
        end
      end
    end
  end
end
