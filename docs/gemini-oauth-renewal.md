# Gemini OAuth credential renewal

## Acceptance verification map

| Criterion | Smallest credible verification |
| --- | --- |
| Implemented capability and bounded exchange; unsupported providers remain unsupported | Permanent capability and service tests in `spec/agent_harness/gemini_credential_refresh_spec.rb` plus the existing authentication suite |
| Native Gemini CLI serialization and reliable epoch-millisecond expiry | Permanent service test that inspects both the returned value and persisted native JSON |
| Explicit credential material and Google OAuth client identity only | Permanent request-contract test with an explicit absolute path, generation, and client ID; documentation inspection for the public contract |
| Atomic writes, caller lease/generation boundary, and rotated-token preservation | Permanent stale-generation, atomic persistence, and omitted-rotation tests |
| Bounded attempts and safe actionable failures that preserve prior bytes | Permanent deadline, one-attempt transport, invalid-grant, and malformed-response tests |
| Existing Claude and Codex behavior remains intact | Focused existing authentication and Codex recovery suites |
| Google accepts the installed-app refresh request in production | External integration evidence; not asserted by synthetic tests and requires authorized Google credentials |

This map records the planned criterion-level evidence before implementation. The
run-local verification receipt records exact commands, revisions, digests,
results, and limitations after validation.

## Public contract

Gemini refresh never discovers credentials from the host or reads shared Gemini
configuration. Select an absolute native `oauth_creds.json` path, inspect its
token-free generation, and pass that generation with the Google OAuth installed-
app client identity that originally authorized the refresh token:

```ruby
metadata = AgentHarness.credential_metadata(
  :gemini,
  credential_path: "/managed/alice/oauth_creds.json"
)

result = AgentHarness.exchange_refresh_token(
  :gemini,
  credential_path: "/managed/alice/oauth_creds.json",
  expected_generation: metadata.fetch(:generation),
  client_id: "explicit-client.apps.googleusercontent.com",
  client_secret: "explicit-client-secret", # omit for public clients
  timeout: 10
)
```

The timeout must be finite, positive, and no greater than 60 seconds. The call
makes one request to Google's OAuth token endpoint. It holds a credential-local
lock, rejects a stale `expected_generation`, and atomically replaces the selected
file only after validating a complete response. Callers must retain their
existing lease around metadata selection and exchange; the generation check
prevents that lease from overwriting a newer harvested token generation.

`result[:credentials]` has the native Gemini CLI keys `:access_token`,
`:refresh_token`, `:scope`, `:token_type`, and `:expiry_date`, where expiry is
epoch milliseconds. `result[:expires_at]` is the same expiry as a UTC `Time`, and
`result[:generation]` selects the newly persisted generation. A rotated refresh
token is persisted and returned; when Google omits rotation, the selected token
is retained.

Failures never contain token values, the native document, or Google's raw
response. `AuthenticationError#error_code` distinguishes
`missing_refresh_material`, `invalid_refresh_token`, `concurrent_update`, and
`invalid_native_credentials`. `CredentialRefreshError` reports retryable
`transport_failure`, `deadline_exceeded`, `throttled`, or
`provider_unavailable`, and non-retryable `provider_rejected` or
`malformed_token_response`. No failed provider exchange modifies the selected
credential.
