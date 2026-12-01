# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "tmpdir"

RSpec.describe "Codex prompt delivery" do
  let(:executor) { AgentHarness::CommandExecutor.new }

  around do |example|
    Dir.mktmpdir("codex-prompt-delivery") do |directory|
      @fake_codex = File.join(directory, "codex")
      File.write(@fake_codex, <<~RUBY)
        #!/usr/bin/env ruby
        require "digest"
        require "json"

        abort "missing stdin sentinel" unless ARGV.last == "-"
        prompt = STDIN.read
        if ENV["WAIT_AFTER_STDIN"]
          File.write(ENV.fetch("PID_FILE"), Process.pid.to_s)
          sleep 30
        end
        receipt = {
          bytes: prompt.bytesize,
          digest: Digest::SHA256.hexdigest(prompt),
          eof: STDIN.eof?
        }
        puts JSON.generate(
          "type" => "item.completed",
          "item" => {"type" => "message", "role" => "assistant", "text" => JSON.generate(receipt)}
        )
      RUBY
      FileUtils.chmod(0o755, @fake_codex)
      example.run
    end
  end

  def provider
    AgentHarness::Providers::Codex.new(executor: executor)
  end

  def receipt_for(prompt)
    allow(AgentHarness::Providers::Codex).to receive(:binary_name).and_return(@fake_codex)
    plan = provider.plan_execution(prompt: prompt)
    result = executor.execute(
      plan.fetch(:command),
      env: plan.fetch(:env),
      stdin_data: plan.fetch(:stdin_data),
      timeout: 5
    )

    JSON.parse(provider.parse_container_output(stdout: result.stdout).output, symbolize_names: true)
  end

  [
    ["short input", "hello"],
    ["input larger than Linux MAX_ARG_STRLEN", "x" * 150_440],
    ["Unicode and shell metacharacters", "snowman: ☃\n$(touch nope); 'quotes' & | < > 🚀"]
  ].each do |description, prompt|
    it "delivers #{description} byte-for-byte and closes stdin" do
      receipt = receipt_for(prompt)

      expect(receipt).to eq(
        bytes: prompt.bytesize,
        digest: Digest::SHA256.hexdigest(prompt),
        eof: true
      )
    end
  end

  it "uses the same stdin contract through send_message" do
    allow(AgentHarness::Providers::Codex).to receive(:binary_name).and_return(@fake_codex)
    prompt = "send_message ☃ $(still-data)"

    receipt = JSON.parse(provider.send_message(prompt: prompt, timeout: 5).output, symbolize_names: true)

    expect(receipt[:digest]).to eq(Digest::SHA256.hexdigest(prompt))
    expect(receipt[:bytes]).to eq(prompt.bytesize)
    expect(receipt[:eof]).to be(true)
  end

  it "cancels a real child after stdin EOF and terminates the process" do
    allow(AgentHarness::Providers::Codex).to receive(:binary_name).and_return(@fake_codex)
    pid_file = File.join(File.dirname(@fake_codex), "pid")
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    cancellation = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at >= 0.1 }

    expect {
      executor.execute(
        provider.plan_execution(prompt: "cancel me").fetch(:command),
        env: {"WAIT_AFTER_STDIN" => "1", "PID_FILE" => pid_file},
        stdin_data: "cancel me",
        cancellation: cancellation,
        timeout: 5
      )
    }.to raise_error(AgentHarness::CancelledError, /Command cancelled/)

    pid = Integer(File.read(pid_file))
    expect { Process.kill(0, pid) }.to raise_error(Errno::ESRCH)
  end
end
