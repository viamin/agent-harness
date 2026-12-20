# frozen_string_literal: true

RSpec.describe AgentHarness::Providers::Opencode, "sandboxed permissions" do
  let(:config) { AgentHarness.build_config(:opencode) }
  let(:provider) { described_class.new(config: config) }

  def plan_permissions(**options)
    plan = provider.plan_execution(prompt: "Inspect the repository", **options)
    [plan, JSON.parse(plan.fetch(:env).fetch("OPENCODE_PERMISSION"))]
  end

  before { config.externally_sandboxed = true }

  it "approves unattended tools only when explicitly requested inside an external sandbox" do
    plan, permissions = plan_permissions(dangerous_mode: true)

    expect(permissions).to eq("*" => "allow")
    expect(plan.fetch(:env)).to include("OPENCODE_DISABLE_PROJECT_CONFIG" => "true")
    expect(plan.fetch(:preparation)).to be_nil
  end

  it "preserves the model and caller runtime without mutating it" do
    runtime = AgentHarness::ProviderRuntime.new(model: "zai/glm-5.3")
    plan, permissions = plan_permissions(dangerous_mode: true, provider_runtime: runtime)

    expect(permissions).to eq("*" => "allow")
    config = JSON.parse(plan.fetch(:preparation).file_writes.first.content)
    expect(config).to include("model" => "zai/glm-5.3")
    expect(config).not_to have_key("permission")
    expect(runtime.metadata).to eq({})
  end

  it "honors an explicit caller permission restriction" do
    runtime = AgentHarness::ProviderRuntime.new(metadata: {config: {permission: {external_directory: "deny"}}})
    plan, permissions = plan_permissions(dangerous_mode: true, provider_runtime: runtime)

    expect(permissions).to eq("external_directory" => "deny")
    config = JSON.parse(plan.fetch(:preparation).file_writes.first.content)
    expect(config).not_to have_key("permission")
  end

  it "treats a null caller permission as absent during unattended execution" do
    runtime = AgentHarness::ProviderRuntime.new(metadata: {config: {permission: nil}})
    plan, permissions = plan_permissions(dangerous_mode: true, provider_runtime: runtime)

    expect(permissions).to eq("*" => "allow")
    config = JSON.parse(plan.fetch(:preparation).file_writes.first.content)
    expect(config).not_to have_key("permission")
  end

  it "treats a false caller permission as absent during unattended execution" do
    runtime = AgentHarness::ProviderRuntime.new(metadata: {config: {permission: false}})
    plan, permissions = plan_permissions(dangerous_mode: true, provider_runtime: runtime)

    expect(permissions).to eq("*" => "allow")
    config = JSON.parse(plan.fetch(:preparation).file_writes.first.content)
    expect(config).not_to have_key("permission")
  end

  it "treats a null caller permission as absent during ordinary execution" do
    runtime = AgentHarness::ProviderRuntime.new(metadata: {config: {permission: nil}})
    plan = provider.plan_execution(prompt: "Inspect the repository", provider_runtime: runtime)
    permissions = JSON.parse(plan.fetch(:preparation).file_writes.first.content).fetch("permission")

    expect(permissions).to eq(described_class::DEFAULT_PERMISSION_CONFIG)
  end

  it "rejects malformed runtime config with the provider-specific error" do
    runtime = AgentHarness::ProviderRuntime.new(metadata: {config: "invalid"})
    calls = [
      -> { provider.plan_execution(prompt: "Inspect the repository", dangerous_mode: true, provider_runtime: runtime) },
      -> { provider.send_message(prompt: "Inspect the repository", dangerous_mode: true, provider_runtime: runtime) }
    ]

    calls.each do |call|
      expect { call.call }
        .to raise_error(AgentHarness::ProviderError, /OpenCode runtime metadata config must be a Hash.*got String/) { |error|
          expect(error.original_error).to be_a(ArgumentError)
        }
    end
  end

  it "retains ordinary permissions without an unattended request" do
    plan = provider.plan_execution(
      prompt: "Inspect the repository",
      provider_runtime: AgentHarness::ProviderRuntime.new(model: "zai/glm-5.3")
    )
    permissions = JSON.parse(plan.fetch(:preparation).file_writes.first.content).fetch("permission")

    expect(permissions).to eq(described_class::DEFAULT_PERMISSION_CONFIG)
  end

  it "does not broaden permissions outside an external sandbox" do
    config.externally_sandboxed = false
    plan = provider.plan_execution(
      prompt: "Inspect the repository",
      dangerous_mode: true,
      provider_runtime: AgentHarness::ProviderRuntime.new(model: "zai/glm-5.3")
    )
    permissions = JSON.parse(plan.fetch(:preparation).file_writes.first.content).fetch("permission")

    expect(permissions).to eq(described_class::DEFAULT_PERMISSION_CONFIG)
    expect(plan.fetch(:env)).not_to have_key("OPENCODE_PERMISSION")
  end

  it "keeps text-only tools denied even during unattended execution" do
    plan = provider.plan_execution(prompt: "Inspect the repository", dangerous_mode: true, tools: :none)
    permissions = JSON.parse(plan.fetch(:preparation).file_writes.first.content).fetch("permission")

    expect(permissions).to eq("*" => "deny")
    expect(plan.fetch(:env)["OPENCODE_PERMISSION"]).to be_nil
  end
end
