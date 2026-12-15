# frozen_string_literal: true

require "tmpdir"

RSpec.describe AgentHarness::Authentication, "Claude native refresh HTTP contract" do
  let(:directory) { Dir.mktmpdir("claude-http-contract-") }
  let(:path) { File.join(directory, ".credentials.json") }
  let(:endpoint) { "https://platform.claude.com/v1/oauth/token" }
  let(:original) do
    JSON.generate("claudeAiOauth" => {
      "accessToken" => "expired-fixture-access", "refreshToken" => "fixture-refresh",
      "expiresAt" => (Time.now - 3600).iso8601, "subscriptionType" => "max"
    })
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("CLAUDE_CONFIG_DIR").and_return(directory)
    File.write(path, original)
  end

  after { FileUtils.remove_entry(directory) }

  it "renews at the native token endpoint with the public Claude Code client identity" do
    request = stub_request(:post, endpoint).with(
      headers: {"Content-Type" => "application/json"},
      body: {grant_type: "refresh_token", refresh_token: "fixture-refresh",
             client_id: "9d1c250a-e61b-44d9-88ed-5944d1962f5e"}
    ).to_return(status: 200, body: JSON.generate(
      access_token: "fresh-fixture-access", refresh_token: "rotated-fixture-refresh", expires_in: 3600
    ))

    described_class.exchange_refresh_token(:claude)

    expect(request).to have_been_requested.once
    expect(JSON.parse(File.read(path)).dig("claudeAiOauth", "accessToken")).to eq("fresh-fixture-access")
    expect(JSON.parse(File.read(path)).dig("claudeAiOauth", "subscriptionType")).to eq("max")
  end

  it "preserves native credentials when the authority rejects the refresh grant" do
    stub_request(:post, endpoint).to_return(status: 400, body: JSON.generate(error: "invalid_grant"))

    expect { described_class.exchange_refresh_token(:claude) }
      .to raise_error(AgentHarness::AuthenticationError) { |error| expect(error.error_code).to eq(:invalid_refresh_token) }
    expect(File.binread(path)).to eq(original)
  end
end
