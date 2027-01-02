# frozen_string_literal: true

require "base64"
require "fileutils"
require "tmpdir"

RSpec.describe AgentHarness::Authentication::CodexDeviceLogin do
  let(:tmp_dir) { Dir.mktmpdir }
  let(:account_id) { "acct-device" }

  after { FileUtils.remove_entry_secure(tmp_dir) if File.exist?(tmp_dir) }

  def jwt(claims)
    payload = Base64.urlsafe_encode64(JSON.generate(claims), padding: false)
    "header.#{payload}.signature"
  end

  def credentials
    token = jwt("exp" => Time.now.to_i + 3600,
      "https://api.openai.com/auth" => {"chatgpt_account_id" => account_id, "chatgpt_plan_type" => "plus"})
    {
      "auth_mode" => "chatgpt",
      "OPENAI_API_KEY" => nil,
      "tokens" => {
        "account_id" => account_id,
        "access_token" => token,
        "refresh_token" => "secret-refresh"
      }
    }
  end

  def executor_for(output: nil, document: credentials, wait_for_cancel: false, raise_on_cancel: false,
    device_url: "https://auth.openai.com/codex/device", prompt: nil)
    Class.new do
      attr_reader :homes, :device_url_seen, :environments

      define_method(:initialize) do
        @homes = []
        @environments = []
      end
      define_method(:which) { |_binary| "/usr/local/bin/codex" }
      define_method(:execute) do |command, env: {}, on_stdout_chunk: nil, on_stderr_chunk: nil, cancellation: nil, **|
        if command == ["codex", "--version"]
          AgentHarness::CommandExecutor::Result.new(stdout: "codex-cli 0.149.1", stderr: "", exit_code: 0, duration: 0)
        else
          @homes << env.fetch("CODEX_HOME")
          @environments << env
          Array(prompt || "Open #{device_url} and enter ABCD-EFGH\n").each do |chunk|
            on_stdout_chunk&.call(chunk)
          end
          @device_url_seen = true
          if wait_for_cancel
            until cancellation.call
              Thread.pass
            end
            raise AgentHarness::CancelledError if raise_on_cancel

            return AgentHarness::CommandExecutor::Result.new(stdout: "", stderr: "cancelled", exit_code: 1, duration: 0)
          end
          return AgentHarness::CommandExecutor::Result.new(stdout: "", stderr: output.to_s, exit_code: 1, duration: 0) if output
          FileUtils.mkdir_p(env.fetch("CODEX_HOME"))
          File.write(File.join(env.fetch("CODEX_HOME"), "auth.json"), JSON.generate(document))
          AgentHarness::CommandExecutor::Result.new(stdout: output.to_s, stderr: "", exit_code: 0, duration: 0)
        end
      end
    end.new
  end

  # Mirrors the prompt the Codex CLI prints for `codex login --device-auth`,
  # split so the device URL and the one-time code arrive in separate chunks.
  def device_code_prompt
    [
      "\nWelcome to Codex [v\x1b[90m0.149.1\x1b[0m]\n" \
        "\x1b[90mOpenAI's command-line coding agent\x1b[0m\n\n" \
        "Follow these steps to sign in with ChatGPT using device code authorization:\n\n" \
        "1. Open this link in your browser and sign in to your account\n" \
        "   \x1b[94mhttps://auth.openai.com/codex/device\x1b[0m\n\n",
      "2. Enter this one-time code \x1b[90m(expires in 15 minutes)\x1b[0m\n" \
        "   \x1b[94mABCD-EFGH\x1b[0m\n\n" \
        "\x1b[90mContinue only if you started this login in Codex. " \
        "If a website or another person gave you this code, cancel.\x1b[0m\n"
    ]
  end

  it "accepts the provider-supported CLI version and completes the login" do
    session = described_class.start(executor: executor_for)
    session.wait

    expect(session.status).to include(state: :success)
  end

  it "rejects a CLI version outside the provider's supported requirement" do
    executor = Class.new do
      attr_reader :login_invoked

      define_method(:which) { |_binary| "/usr/local/bin/codex" }
      define_method(:execute) do |command, **|
        if command == ["codex", "--version"]
          AgentHarness::CommandExecutor::Result.new(stdout: "codex-cli 0.150.0", stderr: "", exit_code: 0, duration: 0)
        else
          @login_invoked = true
          raise "device login should not run for an unsupported CLI version"
        end
      end
    end.new

    session = described_class.start(executor: executor)
    session.wait

    expect(executor.login_invoked).to be_nil
    expect(session.status).to include(state: :failed, error_code: :unsupported_cli)
  end

  it "reports a provider denial without exposing the CLI response" do
    executor = executor_for(output: "Error logging in with device code: device auth failed with status 400")
    session = described_class.start(executor: executor)
    session.wait
    expect(session.status).to include(state: :denied, error_code: :device_auth_denied)
    expect(session.status.to_s).not_to include("device auth failed with status")
  end

  it "classifies the CLI's own device-code window timeout as an expiration" do
    executor = executor_for(output: "Error logging in with device code: device auth timed out after 15 minutes")
    session = described_class.start(executor: executor)
    session.wait
    expect(session.status).to include(state: :expired, error_code: :login_expired)
  end

  it "rejects a container executor because the isolated store is host-local" do
    docker_executor = instance_double(AgentHarness::DockerCommandExecutor)
    allow(docker_executor).to receive(:is_a?).with(AgentHarness::DockerCommandExecutor).and_return(true)
    allow(docker_executor).to receive(:which).with("codex").and_return("/usr/local/bin/codex")
    allow(docker_executor).to receive(:execute)

    expect { described_class.start(executor: docker_executor) }
      .to raise_error(AgentHarness::AuthenticationError) do |error|
        expect(error.provider).to eq(:codex)
        expect(error.error_code).to eq(:sandboxed_executor_unsupported)
      end
    expect(docker_executor).not_to have_received(:execute)
  end

  it "returns device instructions immediately and keeps tokens out of status" do
    session = described_class.start(executor: executor_for)
    session.wait

    expect(session.status).to include(
      state: :success,
      verification_url: "https://auth.openai.com/codex/device",
      user_code: "ABCD-EFGH"
    )
    expect(session.status.to_s).not_to include("secret-refresh")
    expect(session.credentials.fetch(:credentials).dig("tokens", "refresh_token")).to eq("secret-refresh")
    expect(AgentHarness.codex_device_login(session.id)).to equal(session)
  end

  it "raises an actionable error when looking up an unknown session id" do
    expect { AgentHarness.codex_device_login("unknown-id") }
      .to raise_error(AgentHarness::AuthenticationError) do |error|
        expect(error.provider).to eq(:codex)
        expect(error.error_code).to eq(:login_session_unknown)
      end
    expect { AgentHarness.codex_device_login(nil) }
      .to raise_error(AgentHarness::AuthenticationError) do |error|
        expect(error.error_code).to eq(:login_session_unknown)
      end
  end

  it "publishes the device instructions from the ANSI-decorated CLI prompt" do
    session = described_class.start(executor: executor_for(prompt: device_code_prompt))
    session.wait

    expect(session.status).to include(
      state: :success,
      verification_url: "https://auth.openai.com/codex/device",
      user_code: "ABCD-EFGH"
    )
  end

  it "clears inherited credential environment from the isolated store" do
    executor = executor_for
    session = described_class.start(executor: executor)
    session.wait

    environment = executor.environments.first
    expect(environment).to include(
      "HOME" => environment.fetch("CODEX_HOME"),
      "OPENAI_API_KEY" => nil,
      "CODEX_API_KEY" => nil,
      "CODEX_ACCESS_TOKEN" => nil
    )
  end

  it "does not publish a device URL from an untrusted origin" do
    executor = executor_for(wait_for_cancel: true, device_url: "https://attacker.example/codex/device")
    session = described_class.start(executor: executor)
    Thread.pass until executor.device_url_seen

    expect(session.status).not_to have_key(:verification_url)

    expect(session.cancel!).to be true
    session.wait
  end

  it "isolates concurrent stores and can materialize a fresh native runtime" do
    executor = executor_for
    sessions = 2.times.map { described_class.start(executor: executor) }
    sessions.each(&:wait)

    expect(executor.homes).to contain_exactly(*executor.homes.uniq)
    expect(executor.homes).to all(satisfy { |home| !File.exist?(home) })
    path = File.join(tmp_dir, "fresh", "auth.json")
    sessions.first.materialize(path)
    metadata = AgentHarness.credential_metadata(:codex, credential_path: path)
    expect(metadata).to include(billing_mode: :chatgpt_subscription, account_id: account_id, refreshable: true)
    expect(File.stat(path).mode & 0o777).to eq(0o600)

    refreshed = jwt("exp" => Time.now.to_i + 7200,
      "https://api.openai.com/auth" => {"chatgpt_account_id" => account_id})
    stub_request(:post, "https://auth.openai.com/oauth/token").to_return(
      status: 200, body: JSON.generate("access_token" => refreshed, "refresh_token" => "next-refresh")
    )
    result = AgentHarness.exchange_refresh_token(:codex, credential_path: path,
      expected_generation: metadata.fetch(:generation), expected_account_id: account_id, timeout: 1)
    expect(result.fetch(:credentials).dig("tokens", "account_id")).to eq(account_id)
  end

  it "rejects API-key-shaped and malformed native results without returning material" do
    api_key = credentials.merge("auth_mode" => "api_key", "OPENAI_API_KEY" => "sk-secret")
    malformed = described_class.start(executor: executor_for(document: api_key))
    malformed.wait
    expect(malformed.status).to include(state: :failed, error_code: :api_key_credentials)
    expect(malformed.status.to_s).not_to include("sk-secret")

    invalid = described_class.start(executor: executor_for(document: {"auth_mode" => "chatgpt"}))
    invalid.wait
    expect(invalid.status).to include(state: :failed, error_code: :unusable_credentials)
  end

  it "reports disabled device authorization and supports cancellation" do
    disabled_executor = executor_for(output: "device code login is not enabled")
    session = described_class.start(executor: disabled_executor)
    session.wait
    expect(session.status).to include(state: :failed, error_code: :device_auth_disabled)

    chatgpt_disabled = described_class.start(
      executor: executor_for(output: "ChatGPT login is disabled. Use API key login instead.")
    )
    chatgpt_disabled.wait
    expect(chatgpt_disabled.status).to include(state: :failed, error_code: :device_auth_disabled)

    cancelling = described_class.start(executor: executor_for(wait_for_cancel: true))
    expect(cancelling.cancel!).to be true
    cancelling.wait
    expect(cancelling.status).to include(state: :cancelled)
    expect { cancelling.credentials }.to raise_error(AgentHarness::AuthenticationError)
  end

  it "normalizes the production cancellation exception into a cancelled state" do
    session = described_class.start(executor: executor_for(wait_for_cancel: true, raise_on_cancel: true))
    expect(session.cancel!).to be true

    session.wait

    expect(session.status).to include(state: :cancelled)
    expect(session.status).not_to include(error_code: :login_failed)
  end

  it "reports an unsupported CLI without invoking device login" do
    executor = instance_double(AgentHarness::CommandExecutor, which: nil)
    expect(executor).not_to receive(:execute)
    session = described_class.start(executor: executor)
    session.wait
    expect(session.status).to include(state: :failed, error_code: :unsupported_cli)
  end

  it "uses the globally configured executor through the public entry point" do
    executor = executor_for
    configuration = AgentHarness.configuration
    expect(configuration).to receive(:command_executor).and_return(executor)
    allow(AgentHarness::CommandExecutor).to receive(:new).and_return(executor)

    session = AgentHarness.start_codex_device_login
    session.wait

    expect(executor.homes).to include(a_string_starting_with("/tmp/agent-harness-codex-login-"))
  end

  it "classifies non-object JSON credentials as malformed" do
    session = described_class.start(executor: executor_for(document: nil))
    session.wait

    expect(session.status).to include(state: :failed, error_code: :malformed_credentials)
  end

  it "rejects a new login when the session registry is full of active sessions" do
    stub_const("#{described_class}::MAX_SESSIONS", 1)
    described_class.send(:registry).clear
    executor = executor_for(wait_for_cancel: true)
    active = described_class.start(executor: executor)

    expect { described_class.start(executor: executor) }.to raise_error(AgentHarness::AuthenticationError) do |error|
      expect(error.error_code).to eq(:session_limit_reached)
    end
  ensure
    active&.cancel!
    active&.wait
    described_class.send(:registry).clear
  end

  it "reports a provider denial without exposing the CLI response" do
    executor = executor_for(output: "authorization denied: provider detail")
    session = described_class.start(executor: executor)
    session.wait
    expect(session.status).to include(state: :denied, error_code: :device_auth_denied)
    expect(session.status.to_s).not_to include("provider detail")
  end

  it "turns a bounded CLI timeout into an actionable expiration" do
    executor = instance_double(AgentHarness::CommandExecutor, which: "/usr/local/bin/codex")
    allow(executor).to receive(:execute).and_raise(AgentHarness::TimeoutError, "private diagnostic")
    session = described_class.start(executor: executor, timeout: 1)
    session.wait
    expect(session.status).to include(state: :expired, error_code: :login_expired)
    expect(session.status.to_s).not_to include("private diagnostic")
  end

  it "bounds the CLI version probe by a short login timeout" do
    executor = instance_double(AgentHarness::CommandExecutor, which: "/usr/local/bin/codex")
    allow(executor).to receive(:execute).with(["codex", "--version"], timeout: 1)
      .and_raise(AgentHarness::TimeoutError, "private diagnostic")
    session = described_class.start(executor: executor, timeout: 1)
    session.wait

    expect(session.status).to include(state: :expired, error_code: :login_expired)
    expect(session.status.to_s).not_to include("private diagnostic")
  end

  it "does not start device login when cancelled during the CLI version probe" do
    probe_started = Queue.new
    release_probe = Queue.new
    executor = Class.new do
      attr_reader :login_invoked

      define_method(:which) { |_binary| "/usr/local/bin/codex" }
      define_method(:execute) do |command, **|
        if command == ["codex", "--version"]
          probe_started << true
          release_probe.pop
          AgentHarness::CommandExecutor::Result.new(stdout: "codex-cli 0.149.1", stderr: "", exit_code: 0, duration: 0)
        else
          @login_invoked = true
          raise "device login should not be invoked after cancellation"
        end
      end
    end.new

    session = described_class.start(executor: executor)
    probe_started.pop
    expect(session.cancel!).to be true
    release_probe << true

    session.wait

    expect(executor.login_invoked).to be_nil
    expect(session.status).to include(state: :cancelled)
  end
end
