# frozen_string_literal: true

require "digest"
require "json"
require "net/http"
require "openssl"
require "pathname"
require "tempfile"
require "timeout"
require "uri"

module AgentHarness
  module Authentication
    # Bounded refresh of one explicitly selected Gemini CLI oauth_creds.json.
    class GeminiCredentialRefresh
      ENDPOINT = URI("https://oauth2.googleapis.com/token").freeze
      DEFAULT_TIMEOUT = 10
      MAX_TIMEOUT = 60
      LOCK_POLL_INTERVAL = 0.01

      def self.metadata(credential_path:)
        new(credential_path: credential_path).metadata
      end

      def initialize(credential_path:, expected_generation: nil, client_id: nil, client_secret: nil,
        timeout: DEFAULT_TIMEOUT, clock: Time, http_factory: Net::HTTP)
        @path = validate_path(credential_path)
        @expected_generation = expected_generation
        @client_id = client_id
        @client_secret = validate_client_secret(client_secret)
        @timeout = validate_timeout(timeout)
        @clock = clock
        @http_factory = http_factory
      end

      def metadata
        document, bytes = native_document
        expiry = epoch_milliseconds(document["expiry_date"])
        {
          provider: :gemini,
          expires_at: expiry,
          expired: expiry ? expiry <= @clock.now : nil,
          refreshable: non_blank?(document["refresh_token"]),
          generation: digest(bytes)
        }
      rescue JSON::ParserError, TypeError
        auth_error(:invalid_native_credentials, "Selected Gemini credentials are not valid native JSON")
      rescue IOError, SocketError, SystemCallError => error
        transport_error(error)
      end

      def call
        validate_selection!
        deadline = monotonic_time + @timeout
        refresh_under_lock(deadline)
      rescue Timeout::Error
        refresh_error(:transport, :deadline_exceeded, "Gemini credential renewal exceeded its deadline", retryable: true)
      rescue JSON::ParserError, TypeError
        auth_error(:invalid_native_credentials, "Selected Gemini credentials are not valid native JSON")
      rescue IOError, SocketError, SystemCallError => error
        transport_error(error)
      end

      private

      def refresh_under_lock(deadline)
        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
          acquire_lock(lock, deadline)
          original_bytes = read_regular_file
          validate_generation!(original_bytes)
          original = parse_native(original_bytes)
          response = request_refresh(original.fetch("refresh_token"), deadline)
          updated = refreshed_document(original, response)
          persist(original_bytes, updated)
        end
      end

      def validate_path(value)
        unless value.is_a?(String) && Pathname.new(value).absolute?
          raise ArgumentError, "credential_path must be an absolute path"
        end

        value
      end

      def validate_generation(value)
        return value if value.is_a?(String) && value.match?(/\A[0-9a-f]{64}\z/)

        raise ArgumentError, "expected_generation must be a SHA-256 generation"
      end

      def validate_client_id(value)
        return value if non_blank?(value)

        raise ArgumentError, "client_id must be a non-empty string"
      end

      def validate_selection!
        @expected_generation = validate_generation(@expected_generation)
        @client_id = validate_client_id(@client_id)
      end

      def validate_client_secret(value)
        return value if value.nil? || non_blank?(value)

        raise ArgumentError, "client_secret must be nil or a non-empty string"
      end

      def validate_timeout(value)
        if finite_number?(value) && value.positive? && value <= MAX_TIMEOUT
          return value
        end

        raise ArgumentError, "timeout must be greater than zero and at most #{MAX_TIMEOUT} seconds"
      end

      def acquire_lock(lock, deadline)
        loop do
          remaining = remaining_time(deadline)
          return if lock.flock(File::LOCK_EX | File::LOCK_NB)

          IO.select(nil, nil, nil, [remaining, LOCK_POLL_INTERVAL].min)
        end
      end

      def read_regular_file
        File.open(@path, File::RDONLY | File::NONBLOCK) do |file|
          auth_error(:invalid_native_credentials, "Selected Gemini credential path must be a regular file") unless file.stat.file?
          file.read
        end
      end

      def validate_generation!(bytes)
        return if digest(bytes) == @expected_generation

        auth_error(:concurrent_update, "Selected Gemini credentials changed before renewal")
      end

      def parse_native(bytes)
        document = JSON.parse(bytes)
        unless document.is_a?(Hash) && non_blank?(document["refresh_token"])
          auth_error(:missing_refresh_material, "Selected Gemini credentials have no reusable refresh material")
        end
        document
      end

      def native_document
        bytes = read_regular_file
        document = JSON.parse(bytes)
        auth_error(:invalid_native_credentials, "Selected Gemini credentials must be a JSON object") unless document.is_a?(Hash)
        [document, bytes]
      end

      def request_refresh(refresh_token, deadline)
        request = Net::HTTP::Post.new(ENDPOINT)
        request.content_type = "application/x-www-form-urlencoded"
        request.body = URI.encode_www_form(request_fields(refresh_token))
        remaining = remaining_time(deadline)
        response = Timeout.timeout(remaining, Timeout::Error) { http(remaining).request(request) }
        parse_response(response)
      rescue Net::OpenTimeout, Net::ReadTimeout, IOError, OpenSSL::SSL::SSLError,
        SocketError, SystemCallError => error
        transport_error(error)
      end

      def request_fields(refresh_token)
        fields = {grant_type: "refresh_token", refresh_token: refresh_token, client_id: @client_id}
        fields[:client_secret] = @client_secret if @client_secret
        fields
      end

      def http(remaining)
        connection = @http_factory.new(ENDPOINT.host, ENDPOINT.port)
        connection.use_ssl = true
        connection.open_timeout = [remaining, 10].min
        connection.read_timeout = remaining
        connection.write_timeout = remaining if connection.respond_to?(:write_timeout=)
        connection
      end

      def parse_response(response)
        body = parse_body(response.body)
        classify_failure(response, body) unless (200..299).cover?(response.code.to_i)
        valid_success!(body)
        body
      end

      def parse_body(body)
        JSON.parse(body)
      rescue JSON::ParserError, TypeError
        malformed_response
      end

      def classify_failure(response, body)
        status = response.code.to_i
        if body.is_a?(Hash) && body["error"] == "invalid_grant"
          auth_error(:invalid_refresh_token, "Gemini refresh material was rejected; sign in again", status: status)
        end
        return refresh_error(:rate_limited, :throttled, "Gemini credential renewal was throttled", retryable: true, status: status) if status == 429
        return refresh_error(:service_unavailable, :provider_unavailable, "Gemini credential renewal service is unavailable", retryable: true, status: status) if status >= 500

        refresh_error(:credential_refresh, :provider_rejected, "Google OAuth rejected Gemini credential renewal", status: status)
      end

      def valid_success!(body)
        valid = body.is_a?(Hash) && non_blank?(body["access_token"])
        expires_in = body["expires_in"] if body.is_a?(Hash)
        valid &&= finite_number?(expires_in) && expires_in.positive?
        malformed_response unless valid
      end

      def refreshed_document(original, response)
        updated = {}
        updated["access_token"] = response.fetch("access_token")
        updated["refresh_token"] = non_blank?(response["refresh_token"]) ? response["refresh_token"] : original.fetch("refresh_token")
        updated["scope"] = response["scope"] || original["scope"]
        updated["token_type"] = response["token_type"] || original["token_type"]
        updated["expiry_date"] = ((@clock.now.to_f + response.fetch("expires_in")) * 1000).to_i
        malformed_response unless non_blank?(updated["scope"]) && non_blank?(updated["token_type"])
        updated
      end

      def persist(original_bytes, updated)
        directory = File.dirname(@path)
        tempfile = Tempfile.new(".oauth_creds", directory)
        snapshot = Tempfile.new(".oauth_creds_snapshot", directory)
        snapshot_path = snapshot.path
        persisted = JSON.pretty_generate(updated)
        begin
          tempfile.write(persisted)
          tempfile.close
          File.chmod(0o600, tempfile.path)
          snapshot.close!
          File.link(@path, snapshot_path)
          verify_unchanged!(snapshot_path, original_bytes)
          Thread.handle_interrupt(Timeout::Error => :never, Timeout::ExitException => :never) do
            File.rename(tempfile.path, @path)
            restore_concurrent_write!(snapshot_path, original_bytes)
            native_result(updated, persisted)
          end
        ensure
          tempfile.close!
          File.unlink(snapshot_path) if File.exist?(snapshot_path)
        end
      end

      def verify_unchanged!(path, original_bytes)
        return if File.binread(path) == original_bytes

        auth_error(:concurrent_update, "Selected Gemini credentials changed during renewal")
      end

      def restore_concurrent_write!(snapshot_path, original_bytes)
        return if File.binread(snapshot_path) == original_bytes

        File.rename(snapshot_path, @path)
        auth_error(:concurrent_update, "Selected Gemini credentials changed during renewal")
      end

      def native_result(updated, persisted)
        credentials = updated.transform_keys(&:to_sym)
        {
          credentials: credentials,
          expires_at: Time.at(credentials.fetch(:expiry_date) / 1000.0).utc,
          generation: digest(persisted)
        }
      end

      def epoch_milliseconds(value)
        return unless finite_number?(value)

        Time.at(value / 1000.0).utc
      rescue RangeError
        nil
      end

      def malformed_response
        refresh_error(:malformed_response, :malformed_token_response, "Gemini credential renewal returned a malformed result")
      end

      def auth_error(code, message, **context)
        raise AuthenticationError.new(message, provider: :gemini, error_code: code, context: context)
      end

      def refresh_error(category, code, message, retryable: false, **context)
        raise CredentialRefreshError.new(message, provider: :gemini, error_category: category,
          error_code: code, retryable: retryable, context: context)
      end

      def transport_error(error)
        refresh_error(:transport, :transport_failure, "Gemini credential renewal could not reach Google",
          retryable: true, cause_class: error.class.name)
      end

      def remaining_time(deadline)
        remaining = deadline - monotonic_time
        raise Timeout::Error unless remaining.positive?
        remaining
      end

      def monotonic_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      def finite_number?(value) = value.is_a?(Numeric) && !value.is_a?(Complex) && (!value.respond_to?(:finite?) || value.finite?)
      def non_blank?(value) = value.is_a?(String) && !value.strip.empty?
      def digest(bytes) = Digest::SHA256.hexdigest(bytes)
      def lock_path = "#{@path}.lock"
    end
  end
end
