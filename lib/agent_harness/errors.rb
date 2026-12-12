# frozen_string_literal: true

module AgentHarness
  # Base error class for all AgentHarness errors
  class Error < StandardError
    attr_reader :original_error, :context

    def initialize(message = nil, original_error: nil, context: {})
      @original_error = original_error
      @context = context
      super(message)
    end
  end

  # Provider-related errors
  class ProviderError < Error; end

  # Raised when an embedding provider response cannot satisfy the batch contract.
  class MalformedEmbeddingError < ProviderError; end

  class ProviderInstallationError < ProviderError
    attr_reader :provider, :error_category

    def initialize(message = nil, provider: nil, error_category: :installation, **kwargs)
      @provider = provider
      @error_category = error_category
      super(message, **kwargs)
    end
  end

  class ProviderNotFoundError < ProviderError; end

  class ProviderUnavailableError < ProviderError; end

  # Safe, structured failure from a public credential-renewal operation.
  class CredentialRefreshError < Error
    attr_reader :provider, :error_category, :error_code, :retryable, :retry_after

    def initialize(message = nil, provider: nil, error_category: :credential_refresh,
      error_code: :refresh_failed, retryable: false, retry_after: nil, **kwargs)
      @provider = provider
      @error_category = error_category
      @error_code = error_code
      @retryable = retryable
      @retry_after = retry_after
      super(message, **kwargs)
    end
  end

  # Execution errors
  class TimeoutError < Error; end

  # Raised when a duration argument is invalid (non-positive)
  class InvalidDurationError < ArgumentError; end

  class IdleTimeoutError < TimeoutError; end

  class CommandExecutionError < Error; end

  class UnsupportedInputTransportError < ProviderError
    attr_reader :provider, :transport

    def initialize(message = nil, provider: nil, transport: nil, **kwargs)
      @provider = provider
      @transport = transport
      super(message, **kwargs)
    end
  end

  # Raised when a caller cancels a request before a transport attempt.
  class CancelledError < Error; end

  # Rate limiting and circuit breaker errors
  class RateLimitError < Error
    attr_reader :reset_time, :provider, :error_category

    def initialize(message = nil, reset_time: nil, provider: nil, error_category: :rate_limited, **kwargs)
      @reset_time = reset_time
      @provider = provider
      @error_category = error_category
      super(message, **kwargs)
    end
  end

  class CircuitOpenError < Error
    attr_reader :provider

    def initialize(message = nil, provider: nil, **kwargs)
      @provider = provider
      super(message, **kwargs)
    end
  end

  # Authentication errors
  class AuthenticationError < Error
    attr_reader :provider, :error_category, :error_code, :retryable

    def initialize(message = nil, provider: nil, error_category: :authentication,
      error_code: :invalid_credential, retryable: false, **kwargs)
      @provider = provider
      @error_category = error_category
      @error_code = error_code
      @retryable = retryable
      super(message, **kwargs)
    end
  end

  # Raised when valid credentials do not grant access to the requested resource.
  class AuthorizationError < Error
    attr_reader :provider, :error_category, :error_code

    def initialize(message = nil, provider: nil, error_category: :authorization, error_code: :permission_denied, **kwargs)
      @provider = provider
      @error_category = error_category
      @error_code = error_code
      super(message, **kwargs)
    end
  end

  # Auth mismatch errors — raised when the requested transport mode
  # requires credentials that differ from the caller's current auth mode.
  # For example, requesting HTTP text mode with only OAuth/subscription
  # credentials (no API key) would silently shift billing from
  # subscription to API-metered usage.
  class AuthMismatchError < AuthenticationError; end

  # Raised when a provider does not support the requested authentication flow.
  class UnsupportedAuthFlowError < CredentialRefreshError
    def initialize(message = nil, **kwargs)
      super(message, error_category: :unsupported, error_code: :unsupported_capability, **kwargs)
    end
  end

  # Configuration errors
  class ConfigurationError < Error; end

  class ExtensionCompatibilityError < ConfigurationError
    attr_reader :provider, :extension, :report

    def initialize(message = nil, provider: nil, extension: nil, report: nil, **kwargs)
      @provider = provider
      @extension = extension
      @report = report
      super(message, **kwargs)
    end
  end

  # MCP-specific errors
  class McpConfigurationError < ConfigurationError; end

  class McpUnsupportedError < ProviderError
    attr_reader :provider

    def initialize(message = nil, provider: nil, **kwargs)
      @provider = provider
      super(message, **kwargs)
    end
  end

  class McpTransportUnsupportedError < McpUnsupportedError; end

  # Orchestration errors
  class NoProvidersAvailableError < Error
    attr_reader :attempted_providers, :errors

    def initialize(message = nil, attempted_providers: [], errors: {}, **kwargs)
      @attempted_providers = attempted_providers
      @errors = errors
      super(message, **kwargs)
    end
  end
end
