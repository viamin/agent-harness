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
