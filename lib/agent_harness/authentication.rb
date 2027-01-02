# frozen_string_literal: true

require "json"
require "fileutils"
require "net/http"
require "openssl"
require "tempfile"
require "time"
require "uri"

require_relative "authentication/codex_credential_recovery"
require_relative "authentication/gemini_credential_refresh"
require_relative "authentication/codex_device_login"

module AgentHarness
  # Authentication management for CLI agent providers
  #
  # Provides methods for checking auth status, generating OAuth URLs,
  # and refreshing credentials for providers that support it.
  module Authentication
    class << self
      # Check if authentication is valid for a provider
      #
      # @param provider_name [Symbol] the provider name
      # @return [Boolean] true if auth is valid, false otherwise
      def auth_valid?(provider_name)
        status = auth_status(provider_name)
        !!status[:valid]
      end

      # Get detailed authentication status for a provider
      #
      # @param provider_name [Symbol] the provider name
      # @return [Hash] status with :valid, :expires_at, :error keys
      def auth_status(provider_name)
        provider_name = provider_name.to_sym
        case provider_name
        when :claude, :anthropic
          claude_auth_status
        else
          generic_auth_status(provider_name)
        end
      end

      # Get authentication flow capabilities for a provider.
      #
      # @param provider_name [Symbol] the provider name
      # @return [Hash] capabilities with :auth_type, :auth_url, :refresh keys
      # @raise [ProviderNotFoundError] if provider is unknown
      def auth_capabilities(provider_name)
        provider_name = provider_name.to_sym
        provider = resolve_provider(provider_name)
        canonical_name = Providers::Registry.instance.canonical_name(provider_name)
        flow_supported = claude_oauth_flow_provider?(provider_name, canonical_name)
        codex_recovery = canonical_name == :codex
        gemini_refresh = canonical_name == :gemini

        capabilities = {
          auth_type: provider.auth_type,
          auth_url: flow_supported,
          exchange_code: flow_supported,
          refresh: flow_supported,
          exchange: flow_supported || codex_recovery || gemini_refresh
        }
        if codex_recovery
          capabilities[:managed_oauth_recovery] = true
          capabilities[:device_login] = true
        end
        capabilities
      end

      # Check whether OAuth URL generation is supported for a provider.
      #
      # @param provider_name [Symbol] the provider name
      # @return [Boolean] true if auth_url can be called for the provider
      # @raise [ProviderNotFoundError] if provider is unknown
      def auth_url_supported?(provider_name)
        auth_capabilities(provider_name)[:auth_url]
      end

      # Generate an OAuth URL for a provider
      #
      # Only supported for :oauth auth type providers.
      #
      # @param provider_name [Symbol] the provider name
      # @return [String] the OAuth authorization URL
      # @raise [UnsupportedAuthFlowError] if provider doesn't support OAuth
      def auth_url(provider_name)
        provider_name = provider_name.to_sym
        provider = resolve_provider(provider_name)

        unless provider.auth_type == :oauth
          raise UnsupportedAuthFlowError,
            "Provider #{provider_name} uses #{provider.auth_type} auth and does not support OAuth URL generation"
        end

        case provider_name
        when :claude, :anthropic
          claude_auth_url
        else
          raise UnsupportedAuthFlowError,
            "OAuth URL generation is not yet implemented for provider #{provider_name}"
        end
      end

      # Check whether PKCE code exchange is supported for a provider.
      #
      # @param provider_name [Symbol] the provider name
      # @return [Boolean] true if exchange_code can be called for the provider
      # @raise [ProviderNotFoundError] if provider is unknown
      def exchange_code_supported?(provider_name)
        auth_capabilities(provider_name)[:exchange_code]
      end

      # Exchange an OAuth authorization code for tokens using PKCE.
      #
      # Performs the code→token exchange with the provider's token endpoint
      # and stores the resulting credentials in native shape.
      #
      # @param provider_name [Symbol] the provider name
      # @param code [String] the authorization code from the OAuth redirect
      # @param code_verifier [String] the PKCE code verifier used when generating the auth URL
      # @return [Hash] result with :success and :credentials keys
      # @raise [UnsupportedAuthFlowError] if provider doesn't support code exchange
      # @raise [ArgumentError] if code or code_verifier are blank
      # @raise [AuthenticationError] if the token exchange request fails
      def exchange_code(provider_name, code:, code_verifier:)
        provider_name = provider_name.to_sym
        provider = resolve_provider(provider_name)

        unless provider.auth_type == :oauth
          raise UnsupportedAuthFlowError,
            "Provider #{provider_name} uses #{provider.auth_type} auth and does not support PKCE code exchange"
        end

        case provider_name
        when :claude, :anthropic
          exchange_claude_code(code: code, code_verifier: code_verifier)
        else
          raise UnsupportedAuthFlowError,
            "PKCE code exchange is not yet implemented for provider #{provider_name}"
        end
      end

      # Check whether credential refresh is supported for a provider.
      #
      # @param provider_name [Symbol] the provider name
      # @return [Boolean] true if refresh_auth can be called for the provider
      # @raise [ProviderNotFoundError] if provider is unknown
      def refresh_auth_supported?(provider_name)
        auth_capabilities(provider_name)[:refresh]
      end

      # Refresh authentication credentials for a provider
      #
      # For OAuth providers, stores a pre-exchanged token directly.
      # This method accepts a token (not an authorization code) because
      # the OAuth code-exchange flow is provider-specific and should be
      # handled by the caller or a CLI login command before calling this.
      # For API key providers, raises UnsupportedAuthFlowError.
      #
      # @param provider_name [Symbol] the provider name
      # @param token [String] OAuth token to store (must be non-blank)
      # @return [Hash] result with :success key
      # @raise [UnsupportedAuthFlowError] if provider doesn't support credential refresh
      def refresh_auth(provider_name, token: nil)
        provider_name = provider_name.to_sym
        provider = resolve_provider(provider_name)

        unless provider.auth_type == :oauth
          raise UnsupportedAuthFlowError,
            "Provider #{provider_name} uses #{provider.auth_type} auth and does not support credential refresh"
        end

        case provider_name
        when :claude, :anthropic
          refresh_claude_auth(token: token)
        else
          raise UnsupportedAuthFlowError,
            "Credential refresh is not yet implemented for provider #{provider_name}"
        end
      end

      # Check whether refresh-token exchange is supported for a provider.
      #
      # @param provider_name [Symbol] the provider name
      # @return [Boolean] true if exchange_refresh_token can be called
      # @raise [ProviderNotFoundError] if provider is unknown
      def exchange_refresh_token_supported?(provider_name)
        auth_capabilities(provider_name)[:exchange]
      end

      # Exchange a stored refresh token for a fresh access token (and rotated refresh token).
      #
      # Uses the provider-owned credential selection contract, posts refresh material
      # to its OAuth token endpoint, persists rotated tokens, and returns native shape.
      #
      # Serializes through a file lock so that concurrent callers do not race on a
      # single-use/rotating refresh token.  If the token server reports that the
      # refresh token has already been consumed (`refresh_token_reused`), raises
      # +AuthenticationError+ so the caller can trigger a full re-auth.
      #
      # @param provider_name [Symbol] the provider name
      # @return [Hash] provider-native refreshed credential and expiry metadata
      # @raise [UnsupportedAuthFlowError] if provider doesn't support token exchange
      # @raise [AuthenticationError] if refresh material is missing or unrecoverable
      # @raise [CredentialRefreshError] for classified transient or malformed renewal failures
      def exchange_refresh_token(provider_name, **options)
        provider_name = provider_name.to_sym
        provider = resolve_provider(provider_name)
        canonical_name = Providers::Registry.instance.canonical_name(provider_name)

        if canonical_name == :codex
          return CodexCredentialRecovery.new(**options).call
        end

        if canonical_name == :gemini
          return GeminiCredentialRefresh.new(**options).call
        end

        unless provider.auth_type == :oauth
          raise UnsupportedAuthFlowError,
            "Provider #{provider_name} uses #{provider.auth_type} auth and does not support token exchange"
        end

        case provider_name
        when :claude, :anthropic
          exchange_claude_refresh_token(**options)
        else
          raise UnsupportedAuthFlowError,
            "Token exchange is not yet implemented for provider #{provider_name}"
        end
      end

      # Return token-free identity, expiry, billing-mode, and generation facts for
      # one explicitly selected native credential store.
      def credential_metadata(provider_name, credential_path:)
        provider_name = provider_name.to_sym
        resolve_provider(provider_name)
        canonical_name = Providers::Registry.instance.canonical_name(provider_name)
        return CodexCredentialRecovery.metadata(credential_path: credential_path) if canonical_name == :codex
        return GeminiCredentialRefresh.metadata(credential_path: credential_path) if canonical_name == :gemini

        raise UnsupportedAuthFlowError, "Credential metadata is not implemented for provider #{provider_name}"
      end

      # Start an isolated native Codex device login.
      #
      # The returned session can be polled after the initiating request
      # has ended, as long as the polling request is handled by the same
      # process. See {AgentHarness.start_codex_device_login} for the
      # supported options and the session lifecycle methods.
      #
      # @param options [Hash] see {AgentHarness.start_codex_device_login}
      # @return [AgentHarness::Authentication::CodexDeviceLogin]
      # @raise [AuthenticationError] when the in-memory session registry
      #   is full (+error_code: :session_limit_reached+)
      # @raise [ArgumentError] when +:timeout+ is invalid
      def start_codex_device_login(**options)
        CodexDeviceLogin.start(**options)
      end

      # Find a previously started device-login session by its token-free ID.
      #
      # The registry is in-process only, so this only recovers a session
      # started in the same Ruby process.
      #
      # @param id [String] the session id returned by
      #   {start_codex_device_login}
      # @return [AgentHarness::Authentication::CodexDeviceLogin]
      # @raise [AuthenticationError] with
      #   +error_code: :login_session_unknown+ when +id+ is unknown
      #   (including ids older than the in-memory TTL)
      def codex_device_login(id)
        CodexDeviceLogin.find(id)
      end

      private

      def claude_oauth_flow_provider?(requested_name, canonical_name)
        [:claude, :anthropic].include?(requested_name) || canonical_name == :claude
      end

      def resolve_provider(provider_name)
        klass = Providers::Registry.instance.get(provider_name)
        canonical_name = Providers::Registry.instance.canonical_name(provider_name)
        config = provider_config_for(provider_name, canonical_name: canonical_name)
        executor = AgentHarness.configuration.command_executor
        logger = AgentHarness.logger

        provider = if klass.respond_to?(:build_provider_instance, true)
          klass.send(:build_provider_instance, config: config, executor: executor, logger: logger)
        else
          klass.new(config: config, executor: executor, logger: logger)
        end

        # Ensure the executor is available even when the provider constructor
        # accepts only a subset of keywords (e.g. config: only).
        if provider.respond_to?(:executor=) && provider.executor.nil?
          provider.executor = executor
        elsif !provider.respond_to?(:executor)
          provider.define_singleton_method(:executor) { executor }
        end

        provider
      rescue ConfigurationError
        raise ProviderNotFoundError, "Unknown provider: #{provider_name}"
      end

      # Claude Code auth status check
      def claude_auth_status
        credentials = read_claude_credentials
        return {valid: false, expires_at: nil, error: "No credentials found"} unless credentials

        token, expires_at = extract_claude_token(credentials)
        if token
          if expires_at && expires_at < Time.now
            {valid: false, expires_at: expires_at, error: "Session expired"}
          else
            {valid: true, expires_at: expires_at, error: nil}
          end
        else
          {valid: false, expires_at: nil, error: "No authentication token found"}
        end
      rescue IOError, JSON::ParserError => e
        {valid: false, expires_at: nil, error: e.message}
      end

      # Generic auth status for non-Claude providers
      def generic_auth_status(provider_name)
        provider = resolve_provider(provider_name)

        # Prefer a provider-specific auth_status hook when available
        if provider.respond_to?(:auth_status)
          return provider.auth_status
        end

        if provider.auth_type == :api_key
          {valid: false, expires_at: nil, error: "Auth status check not implemented for api_key providers"}
        else
          {valid: false, expires_at: nil, error: "Auth status check not implemented for #{provider_name}"}
        end
      rescue ProviderNotFoundError => e
        {valid: false, expires_at: nil, error: e.message}
      end

      def claude_auth_url
        "https://claude.ai/oauth/authorize"
      end

      def claude_token_url
        "https://claude.ai/oauth/token"
      end

      # Public OAuth client_id for the Claude Code CLI. This value is the
      # well-known public client identifier used by the Claude Code CLI's
      # PKCE login flow; callers building the auth_url must use the same
      # client_id so the token exchange succeeds.
      def claude_oauth_client_id
        "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
      end

      # Redirect URI registered for the Claude Code CLI OAuth client. Must
      # match the redirect_uri used in the authorization request — per RFC
      # 6749 §4.1.3 the token endpoint validates that they are identical.
      def claude_oauth_redirect_uri
        "https://console.anthropic.com/oauth/code/callback"
      end

      def exchange_claude_code(code:, code_verifier:)
        raise ArgumentError, "code must be a non-empty string" unless code.is_a?(String) && !code.strip.empty?
        raise ArgumentError, "code_verifier must be a non-empty string" unless code_verifier.is_a?(String) && !code_verifier.strip.empty?

        uri = URI.parse(claude_token_url)
        request = Net::HTTP::Post.new(uri)
        request.content_type = "application/json"
        # Include client_id and redirect_uri per RFC 6749 §4.1.3: the token
        # endpoint requires client_id for public clients and redirect_uri
        # when one was sent in the authorization request. Callers using
        # claude_auth_url are expected to build the authorization request
        # with these same values.
        request.body = JSON.generate({
          grant_type: "authorization_code",
          client_id: claude_oauth_client_id,
          redirect_uri: claude_oauth_redirect_uri,
          code: code.strip,
          code_verifier: code_verifier.strip
        })

        response = Net::HTTP.start(uri.host, uri.port, use_ssl: true) do |http|
          http.open_timeout = 10
          http.read_timeout = 30
          http.request(request)
        end

        unless response.is_a?(Net::HTTPSuccess)
          error_body = begin
            JSON.parse(response.body)
          rescue JSON::ParserError
            {"error" => response.body}
          end
          raise AuthenticationError.new(
            "PKCE code exchange failed (HTTP #{response.code}): #{error_body["error"] || error_body["error_description"] || response.body}",
            provider: :claude
          )
        end

        token_data = JSON.parse(response.body)

        unless token_data["access_token"].is_a?(String) && !token_data["access_token"].strip.empty?
          raise AuthenticationError.new(
            "PKCE code exchange returned no access_token",
            provider: :claude
          )
        end

        store_claude_token_response(token_data)
      end

      def store_claude_token_response(token_data)
        credentials_path = claude_credentials_path
        dir = File.dirname(credentials_path)
        FileUtils.mkdir_p(dir, mode: 0o700)

        lock_path = "#{credentials_path}.lock"
        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)

          credentials = read_claude_credentials
          credentials = {} unless credentials.is_a?(Hash)

          if credentials.key?("claudeAiOauth")
            # Preserve the native claudeAiOauth shape so extract_claude_token
            # picks up the newly exchanged token instead of a stale nested value.
            oauth = credentials["claudeAiOauth"]
            oauth = {} unless oauth.is_a?(Hash)
            oauth["accessToken"] = token_data["access_token"]
            oauth["refreshToken"] = token_data["refresh_token"] if token_data["refresh_token"]
            if token_data["expires_in"]
              oauth["expiresAt"] = (Time.now + token_data["expires_in"].to_i).iso8601
            else
              oauth.delete("expiresAt")
            end
            credentials["claudeAiOauth"] = oauth
          else
            credentials["oauth_token"] = token_data["access_token"]
            credentials["refreshToken"] = token_data["refresh_token"] if token_data["refresh_token"]
            if token_data["expires_in"]
              credentials["expiresAt"] = (Time.now + token_data["expires_in"].to_i).iso8601
            else
              credentials.delete("expiresAt")
              credentials.delete("expires_at")
            end
          end

          tmpfile = Tempfile.new(".credentials", dir)
          begin
            tmpfile.write(JSON.pretty_generate(credentials))
            tmpfile.close
            File.chmod(0o600, tmpfile.path)
            File.rename(tmpfile.path, credentials_path)
          rescue
            tmpfile.close!
            raise
          end
        end

        {success: true, credentials: token_data}
      end

      def provider_config_for(requested_name, canonical_name:)
        requested_key = requested_name.to_sym
        canonical_key = canonical_name.to_sym

        AgentHarness.configuration.providers[requested_key] ||
          AgentHarness.configuration.providers[canonical_key]
      end

      def refresh_claude_auth(token: nil)
        raise ArgumentError, "token must be a non-empty string" unless token.is_a?(String) && !token.strip.empty?

        credentials_path = claude_credentials_path
        dir = File.dirname(credentials_path)
        FileUtils.mkdir_p(dir, mode: 0o700)

        lock_path = "#{credentials_path}.lock"
        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)

          credentials = read_claude_credentials
          credentials = {} unless credentials.is_a?(Hash)

          if credentials.key?("claudeAiOauth")
            # Preserve the native claudeAiOauth shape
            oauth = credentials["claudeAiOauth"]
            oauth = {} unless oauth.is_a?(Hash)
            oauth["accessToken"] = token.strip
            oauth.delete("expiresAt")
            credentials["claudeAiOauth"] = oauth
          else
            credentials["oauth_token"] = token.strip
            # Clear any existing expiry metadata so refreshed tokens are not treated as expired
            credentials.delete("expiresAt")
            credentials.delete("expires_at")
          end

          # Write under a file lock using tempfile + rename to avoid corruption and lost updates on concurrent refreshes
          tmpfile = Tempfile.new(".credentials", dir)
          begin
            tmpfile.write(JSON.pretty_generate(credentials))
            tmpfile.close
            File.chmod(0o600, tmpfile.path)
            File.rename(tmpfile.path, credentials_path)
          rescue
            tmpfile.close!
            raise
          end
        end

        {success: true}
      end

      # Token endpoint used for Claude OAuth refresh-token exchange.
      CLAUDE_TOKEN_ENDPOINT = URI("https://platform.claude.com/v1/oauth/token").freeze

      def exchange_claude_refresh_token(timeout: 10)
        validate_claude_refresh_timeout!(timeout)
        credentials_path = claude_credentials_path
        lock_path = "#{credentials_path}.lock"

        dir = File.dirname(credentials_path)
        FileUtils.mkdir_p(dir, mode: 0o700)

        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)

          credentials = read_claude_credentials
          refresh_token = credentials&.dig("claudeAiOauth", "refreshToken")
          refresh_token = nil if refresh_token.is_a?(String) && refresh_token.strip.empty?

          unless refresh_token
            raise AuthenticationError.new(
              "No refresh token found in Claude credentials",
              provider: :claude,
              error_code: :missing_refresh_token
            )
          end

          response_body = post_token_exchange(refresh_token, timeout: timeout)

          validate_claude_token_response!(response_body)

          access_token = response_body["access_token"]
          new_refresh_token = response_body["refresh_token"]
          expires_in = response_body["expires_in"]

          expires_at = expires_in ? (Time.now + expires_in).iso8601 : nil

          existing_oauth = credentials["claudeAiOauth"]
          oauth_block = existing_oauth.is_a?(Hash) ? existing_oauth.dup : {}
          oauth_block.merge!({
            "accessToken" => access_token,
            "refreshToken" => new_refresh_token,
            "expiresAt" => expires_at
          })

          credentials["claudeAiOauth"] = oauth_block
          credentials["oauth_token"] = access_token
          credentials.delete("expiresAt")
          credentials.delete("expires_at")
          credentials["expiresAt"] = expires_at

          tmpfile = Tempfile.new(".credentials", dir)
          begin
            tmpfile.write(JSON.pretty_generate(credentials))
            tmpfile.close
            File.chmod(0o600, tmpfile.path)
            File.rename(tmpfile.path, credentials_path)
          rescue
            tmpfile.close!
            raise
          end

          {claudeAiOauth: oauth_block.transform_keys(&:to_sym)}
        end
      end

      def post_token_exchange(refresh_token, timeout: 10)
        http = Net::HTTP.new(CLAUDE_TOKEN_ENDPOINT.host, CLAUDE_TOKEN_ENDPOINT.port)
        http.use_ssl = true
        http.open_timeout = timeout
        http.read_timeout = timeout

        request = Net::HTTP::Post.new(CLAUDE_TOKEN_ENDPOINT.path)
        request["Content-Type"] = "application/json"
        request.body = JSON.generate({
          grant_type: "refresh_token",
          client_id: claude_oauth_client_id,
          refresh_token: refresh_token
        })

        response = http.request(request)

        body = begin
          JSON.parse(response.body)
        rescue JSON::ParserError, TypeError
          {}
        end

        classify_claude_token_failure(response, body) unless response.is_a?(Net::HTTPSuccess)

        body
      rescue Timeout::Error => error
        raise_claude_transport_error(error, timeout: true)
      rescue IOError, SocketError, SystemCallError, OpenSSL::SSL::SSLError,
        Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Net::ProtocolError => error
        raise_claude_transport_error(error)
      end

      CLAUDE_GRANT_ERRORS = {
        "invalid_grant" => :invalid_refresh_token,
        "refresh_token_reused" => :refresh_token_reused,
        "refresh_token_revoked" => :refresh_token_revoked,
        "refresh_token_expired" => :refresh_token_expired
      }.freeze

      def classify_claude_token_failure(response, body)
        status = response.code.to_i
        provider_code = body["error"] || body["code"] if body.is_a?(Hash)
        grant_code = CLAUDE_GRANT_ERRORS[provider_code.to_s]
        return raise_claude_grant_error(grant_code, status) if grant_code
        return raise_claude_throttled(response, status) if status == 429
        return raise_claude_request_timeout(status) if status == 408
        return raise_claude_service_failure(status) if status >= 500

        raise CredentialRefreshError.new(
          "Claude OAuth authority rejected credential renewal",
          provider: :claude,
          error_category: :credential_refresh,
          error_code: :provider_rejected,
          context: {status: status}
        )
      end

      def raise_claude_grant_error(code, status)
        raise AuthenticationError.new(
          "Claude refresh material is no longer usable; sign in again",
          provider: :claude,
          error_code: code,
          context: {status: status}
        )
      end

      def raise_claude_throttled(response, status)
        retry_after = response["Retry-After"].to_s
        retry_after = retry_after.to_i if retry_after.match?(/\A\d+\z/) && retry_after.to_i <= 3600
        retry_after = nil unless retry_after.is_a?(Integer)
        raise CredentialRefreshError.new(
          "Claude credential renewal was throttled",
          provider: :claude,
          error_category: :rate_limited,
          error_code: :throttled,
          retryable: true,
          retry_after: retry_after,
          context: {status: status}
        )
      end

      def raise_claude_service_failure(status)
        raise CredentialRefreshError.new(
          "Claude credential renewal service is unavailable",
          provider: :claude,
          error_category: :service_unavailable,
          error_code: :provider_unavailable,
          retryable: true,
          context: {status: status}
        )
      end

      def raise_claude_request_timeout(status)
        raise CredentialRefreshError.new(
          "Claude credential renewal timed out",
          provider: :claude,
          error_category: :transport,
          error_code: :timeout,
          retryable: true,
          context: {status: status}
        )
      end

      def raise_claude_transport_error(error, timeout: false)
        message = timeout ? "Claude credential renewal timed out" : "Claude credential renewal could not reach the provider"
        code = timeout ? :timeout : :transport_failure
        raise CredentialRefreshError.new(
          message,
          provider: :claude,
          error_category: :transport,
          error_code: code,
          retryable: true,
          context: {cause_class: error.class.name}
        ), cause: nil
      end

      def validate_claude_token_response!(body)
        return raise_malformed_claude_token_response unless body.is_a?(Hash)

        valid = non_blank?(body["access_token"]) && non_blank?(body["refresh_token"])
        expires_in = body["expires_in"]
        valid &&= expires_in.nil? || (expires_in.is_a?(Numeric) && expires_in.finite? && expires_in.positive?)
        return if valid

        raise_malformed_claude_token_response
      end

      def raise_malformed_claude_token_response
        raise CredentialRefreshError.new(
          "Claude credential renewal returned a malformed result",
          provider: :claude,
          error_category: :malformed_response,
          error_code: :malformed_token_response
        )
      end

      def validate_claude_refresh_timeout!(timeout)
        valid = timeout.is_a?(Numeric) && (!timeout.respond_to?(:finite?) || timeout.finite?)
        return if valid && timeout.positive? && timeout <= 60

        raise ArgumentError, "timeout must be greater than zero and at most 60 seconds"
      end

      # Extract a usable token and expiry from Claude credentials,
      # supporting both the native claudeAiOauth shape and the legacy
      # top-level oauth_token/apiKey shape.
      #
      # @return [Array(String, Time)] token and parsed expiry, or nils
      def extract_claude_token(credentials)
        # Prefer the native claudeAiOauth nested shape written by the Claude CLI
        if credentials.key?("claudeAiOauth")
          oauth = credentials["claudeAiOauth"]
          if oauth.is_a?(Hash)
            access_token = oauth["accessToken"]
            if non_blank?(access_token)
              expires_at = parse_expiry(oauth["expiresAt"])
              return [access_token, expires_at]
            end
          end
        end

        # Fall back to the legacy top-level shape
        oauth_token = credentials["oauth_token"]
        api_key = credentials["apiKey"]
        token = [oauth_token, api_key].find { |t| non_blank?(t) }
        expires_at = parse_expiry(credentials["expiresAt"] || credentials["expires_at"]) if token
        [token, expires_at]
      end

      def non_blank?(value)
        value.is_a?(String) && !value.strip.empty?
      end

      def read_claude_credentials
        path = claude_credentials_path
        return nil unless File.exist?(path)

        JSON.parse(File.read(path))
      rescue Errno::ENOENT
        # File was removed between the existence check and the read; treat as missing
        nil
      rescue Errno::EACCES => e
        raise IOError, "Permission denied when reading Claude credentials at #{path}: #{e.message}"
      rescue JSON::ParserError => e
        raise JSON::ParserError, "Invalid JSON in Claude credentials at #{path}: #{e.message}"
      end

      def claude_credentials_path
        config_dir = ENV["CLAUDE_CONFIG_DIR"] || File.expand_path("~/.claude")
        File.join(config_dir, ".credentials.json")
      end

      def parse_expiry(value)
        return nil unless value

        case value
        when Time
          value
        when Integer, Float
          Time.at(value)
        when String
          Time.parse(value)
        end
      rescue ArgumentError
        nil
      end
    end
  end
end
