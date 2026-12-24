# frozen_string_literal: true

require "digest"
require "etc"
require "fileutils"
require "json"
require "tmpdir"

RSpec.describe "OpenCode prompt delivery" do
  let(:executor) { AgentHarness::CommandExecutor.new }

  around do |example|
    Dir.mktmpdir("opencode-prompt-delivery") do |directory|
      @fake_opencode = File.join(directory, "opencode")
      File.write(@fake_opencode, <<~RUBY)
        #!/usr/bin/env ruby
        require "digest"
        require "json"

        abort "unexpected positional prompt" unless ARGV.first == "run" && ARGV.drop(1).none? { |arg| arg.include?("receipt-prompt") }
        prompt = STDIN.read
        if ENV["WAIT_AFTER_STDIN"]
          File.write(ENV.fetch("PID_FILE"), Process.pid.to_s)
          sleep 30
        end
        puts JSON.generate(
          bytes: prompt.bytesize,
          digest: Digest::SHA256.hexdigest(prompt),
          eof: STDIN.eof?,
          argv: ARGV,
          runtime: RUBY_DESCRIPTION
        )
      RUBY
      FileUtils.chmod(0o755, @fake_opencode)
      example.run
    end
  end

  def provider
    AgentHarness::Providers::Opencode.new(executor: executor)
  end

  def with_fake_binary
    contract = AgentHarness::Providers::Opencode.installation_contract.merge(binary_name: @fake_opencode).freeze
    allow(AgentHarness::Providers::Opencode).to receive(:installation_contract).and_return(contract)
    yield
  end

  def receipt_for(prompt, extra_env: {})
    with_fake_binary do
      plan = provider.plan_execution(prompt: prompt)
      result = executor.execute(
        plan.fetch(:command),
        env: plan.fetch(:env).merge(extra_env),
        stdin_data: plan.fetch(:stdin_data),
        timeout: 5
      )
      JSON.parse(result.stdout, symbolize_names: true)
    end
  end

  [
    ["short input", "receipt-prompt"],
    ["input larger than Linux MAX_ARG_STRLEN", "receipt-prompt" + ("x" * 150_440)],
    ["Unicode and shell metacharacters", "receipt-prompt ☃\n$(touch nope); 'quotes' & | < > 🚀"]
  ].each do |description, prompt|
    it "delivers #{description} byte-for-byte and closes stdin" do
      receipt = receipt_for(prompt)

      expect(receipt).to include(
        bytes: prompt.bytesize,
        digest: Digest::SHA256.hexdigest(prompt),
        eof: true,
        argv: ["run", "--format", "json"]
      )
    end
  end

  it "delivers the exact prompt under combined argv and environment pressure" do
    pressure = 400.times.to_h { |index| ["OPENCODE_PRESSURE_#{index}", "e" * 2_048] }
    prompt = "receipt-prompt pressure ☃"

    page_size = Etc.sysconf(Etc::SC_PAGESIZE)
    per_string_limit = (page_size * 32) - 1
    env_bytes = pressure.sum { |key, value| key.bytesize + value.bytesize + 2 }
    expect(env_bytes).to be > per_string_limit

    receipt = receipt_for(prompt, extra_env: pressure)

    expect(receipt[:digest]).to eq(Digest::SHA256.hexdigest(prompt))
    expect(receipt[:bytes]).to eq(prompt.bytesize)
  end

  it "uses the same stdin contract through send_message" do
    prompt = "receipt-prompt send_message ☃ $(still-data)"

    response = with_fake_binary { provider.send_message(prompt: prompt, timeout: 5) }
    receipt = JSON.parse(response.output, symbolize_names: true)

    expect(receipt[:digest]).to eq(Digest::SHA256.hexdigest(prompt))
    expect(receipt[:eof]).to be(true)
  end

  it "cancels after stdin EOF and terminates the real child process" do
    pid_file = File.join(File.dirname(@fake_opencode), "pid")
    plan = with_fake_binary { provider.plan_execution(prompt: "receipt-prompt cancel") }

    expect {
      executor.execute(
        plan.fetch(:command),
        env: plan.fetch(:env).merge("WAIT_AFTER_STDIN" => "1", "PID_FILE" => pid_file),
        stdin_data: plan.fetch(:stdin_data),
        cancellation: -> { File.exist?(pid_file) },
        timeout: 5
      )
    }.to raise_error(AgentHarness::CancelledError, /Command cancelled/)

    pid = Integer(File.read(pid_file))
    expect { Process.kill(0, pid) }.to raise_error(Errno::ESRCH)
  end
end
