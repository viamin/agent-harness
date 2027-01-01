# Isolated Codex subscription device login

`AgentHarness.start_codex_device_login` starts the supported native Codex CLI
device flow without using the operator's existing `HOME` or `CODEX_HOME`.
The current supported CLI is **0.180.0** and the command is
`codex login --device-auth`.

The call is intentionally asynchronous:

```ruby
login = AgentHarness.start_codex_device_login(timeout: 900)
initial = login.status
# Store login.id; a later HTTP request can recover the session by ID.
login = AgentHarness.codex_device_login(initial.fetch(:id))
login.wait
result = login.credentials # the only secret-bearing operation
login.materialize("/isolated/codex/auth.json")
```

While the user completes the browser step, `status` contains `:pending`,
`:verification_url`, and `:user_code`. Terminal states are `:success`,
`:denied`, `:expired`, `:cancelled`, and `:failed`; failures include a safe
`:error_code` such as `:device_auth_disabled`, `:unsupported_cli`,
`:malformed_credentials`, or `:api_key_credentials`. Status never contains
tokens, device-auth identifiers, raw CLI output, or provider responses.

`credentials` returns `{ credentials:, metadata: }` only after success. The
native credential document is checked for ChatGPT subscription mode, matching
account identity, a future access-token expiry, and a reusable refresh token.
API-key material is rejected. `materialize` writes mode `0600` native
`auth.json` material to a caller-owned fresh `CODEX_HOME`; the resulting path
can be passed to `credential_metadata` and `exchange_refresh_token` under the
existing managed recovery contract.

Every session gets a private mode `0700` temporary `CODEX_HOME` and `HOME`.
The temporary directory is removed after success, failure, timeout, or
cancellation. The session also clears inherited `OPENAI_API_KEY`,
`CODEX_API_KEY`, and `CODEX_ACCESS_TOKEN` values before starting Codex, so an
API key cannot take precedence over the device login.

## Opt-in smoke test

On a machine with Codex CLI **0.180.0** installed, run the following only with
an account authorized to sign in. Do not print or persist `credentials` or the
native file outside the isolated destination:

```ruby
require "fileutils"
require "tmpdir"

login = AgentHarness.start_codex_device_login
puts login.status.slice(:id, :verification_url, :user_code)
login.wait
raise login.status.inspect unless login.state == :success
runtime = Dir.mktmpdir("codex-runtime-")
begin
  login.materialize(File.join(runtime, "auth.json"))
  puts login.status.fetch(:metadata).slice(:account_id, :billing_mode, :expires_at, :refreshable)
  # Run the downstream Codex/recovery check here, while runtime exists.
ensure
  FileUtils.remove_entry_secure(runtime)
end
```

Clean up the directory created by the smoke test immediately after the
downstream runtime check. The smoke test requires real browser/provider access;
the repository tests use deterministic fake CLI results and do not establish
that external behavior.
