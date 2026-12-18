# Claude OAuth credential renewal

`AgentHarness.exchange_refresh_token(:claude)` renews the refresh token in the
Claude native credential store under a file lock. It uses finite network
timeouts (10 seconds by default, configurable with `timeout:` up to 60 seconds)
and replaces the native file only after a complete token result is validated.

Failures expose provider-owned interpretation through stable, token-free
attributes. Callers must use these attributes rather than provider response
text; raw provider bodies and native credential contents are never included in
the error message or context.

| Error class | `error_category` | `error_code` | `retryable` | Caller action |
| --- | --- | --- | --- | --- |
| `CredentialRefreshError` | `transport` | `timeout`, `transport_failure` | `true` | Defer with a bounded retry |
| `CredentialRefreshError` | `rate_limited` | `throttled` | `true` | Defer; honor `retry_after` when present |
| `CredentialRefreshError` | `service_unavailable` | `provider_unavailable` | `true` | Defer with a bounded retry |
| `CredentialRefreshError` | `credential_refresh` | `provider_rejected` | `false` | Preserve credentials and report the rejection |
| `AuthenticationError` | `authentication` | `invalid_refresh_token`, `refresh_token_reused`, `refresh_token_revoked`, `refresh_token_expired`, `missing_refresh_token` | `false` | Select newer credentials or sign in again |
| `UnsupportedAuthFlowError` | `unsupported` | `unsupported_capability` | `false` | Do not retry this capability |
| `CredentialRefreshError` | `malformed_response` | `malformed_token_response` | `false` | Preserve credentials and report incompatibility |

`context` contains only allowlisted metadata: an HTTP `status`, or the class
name of a transport failure. `retry_after` is accepted only as an integer from
0 through 3600 seconds. An unsuccessful renewal leaves the canonical native
credential bytes unchanged.
