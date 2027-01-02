# Isolated Codex subscription device login

`AgentHarness.start_codex_device_login` starts the supported native Codex CLI
device flow without using the operator's existing `HOME` or `CODEX_HOME`.
The flow requires the Codex CLI version supported by the provider
(`Providers::Codex::SUPPORTED_CLI_VERSION`, currently 0.149.1 — the same
requirement that governs `installation_contract` and the vendor pin) and the
command is `codex login --device-auth`.

The call is intentionally asynchronous:

```ruby
login = AgentHarness.start_codex_device_login(timeout: 900)

# Poll `status` until the provider's device instructions are published
# (they arrive after the CLI prints its device prompt, which follows the
# version probe and first streamed chunk). Until then, status only
# exposes :id and :state.
loop do
  current = login.status
  break if current[:verification_url] && current[:user_code]
  raise current.inspect unless current.fetch(:state) == :pending
  sleep 0.1
end
published = login.status
# Hand `published.fetch(:verification_url)` / `:user_code` to the browser
# step here. Store `published.fetch(:id)`; a later HTTP request in the
# **same process** can recover the session by ID.
login = AgentHarness.codex_device_login(published.fetch(:id))
login.wait
result = login.credentials # the only secret-bearing operation
login.materialize("/isolated/codex/auth.json")
```

> **Single-process only.** The session registry is held in a class-level
> variable inside the process that called `start_codex_device_login`. A
> different worker process (Puma cluster worker, Sidekiq process, separate
> host) cannot recover the session. `AgentHarness.codex_device_login(id)`
> raises `AgentHarness::AuthenticationError` with
> `error_code: :login_session_unknown` for an unknown id — including ids
> older than the in-memory TTL — so callers receive an explicit,
> actionable failure rather than a `NoMethodError` on `nil`. Deploy so the
> polling request reaches the same worker that started the login (for
> example, by pinning the session to the worker in your routing layer),
> or keep the initiating request open long enough to drive the login to a
> terminal state.

While the user completes the browser step, `status` contains `:pending`,
`:verification_url`, and `:user_code`. Terminal states are `:success`,
`:denied`, `:expired`, `:cancelled`, and `:failed`; failures include a safe
`:error_code` such as `:device_auth_disabled`, `:unsupported_cli`,
`:malformed_credentials`, or `:api_key_credentials`. Status never contains
tokens, device-auth identifiers, raw CLI output, or provider responses.

The CLI does not distinguish a user denial from other provider poll
failures: `codex login --device-auth` reports every non-pending token-poll
rejection as `device auth failed with status {status}` (the provider's error
body is not printed), so that output is classified as `:denied` with
`:device_auth_denied`. The CLI's own 15-minute device-code window reports
`device auth timed out`, which is classified as `:expired` with
`:login_expired`.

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

Because that temporary store is host-local, the flow requires a host-local
executor. Starting a session with `AgentHarness::DockerCommandExecutor`
raises `AgentHarness::AuthenticationError` with
`error_code: :sandboxed_executor_unsupported`: `docker exec` would write
`auth.json` inside the container, where the session cannot read it back, so a
successful subscription login would be misreported. Configure a plain
`AgentHarness::CommandExecutor` (the default) for the process that starts
device logins.

## Opt-in smoke test

On a machine with the supported Codex CLI version (currently 0.149.1) installed,
run the following only with an account authorized to sign in. Do not print or
persist `credentials` or the native file outside the isolated destination:

```ruby
require "fileutils"
require "tmpdir"

login = AgentHarness.start_codex_device_login

# Block until the device instructions are published (or the session has
# already finished). `status` returns only :id and :state until Codex has
# streamed its device prompt.
loop do
  current = login.status
  break if current[:verification_url] && current[:user_code]
  break unless current.fetch(:state) == :pending
  sleep 0.1
end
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
