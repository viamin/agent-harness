# frozen_string_literal: true

require "digest"
require "fileutils"
require "tmpdir"

RSpec.describe "Gemini OAuth credential refresh" do
  let(:directory) { Dir.mktmpdir }
  let(:credential_path) { File.join(directory, "oauth_creds.json") }
  let(:original) do
    {
      "access_token" => "old-access",
      "refresh_token" => "selected-refresh",
      "scope" => "openid email",
      "token_type" => "Bearer",
      "expiry_date" => 1_700_000_000_000
    }
  end
  let(:response_body) do
    {
      "access_token" => "new-access",
      "refresh_token" => "rotated-refresh",
      "scope" => "openid email profile",
      "token_type" => "Bearer",
      "expires_in" => 3600
    }
  end
  let(:clock) { class_double(Time, now: Time.at(1_800_000_000).utc) }

  before { File.write(credential_path, JSON.generate(original)) }
  after { FileUtils.rm_rf(directory) }

  def generation
    Digest::SHA256.hexdigest(File.binread(credential_path))
  end

  def response(status: 200, body: response_body, retry_after: nil)
    response_class = (200..299).cover?(status) ? Net::HTTPOK : Net::HTTPBadRequest
    instance_double(response_class, code: status.to_s, body: JSON.generate(body)).tap do |result|
      allow(result).to receive(:[]).and_return(retry_after)
    end
  end

  def http_returning(value)
    instance_double(Net::HTTP).tap do |http|
      allow(http).to receive(:use_ssl=)
      allow(http).to receive(:open_timeout=)
      allow(http).to receive(:read_timeout=)
      allow(http).to receive(:write_timeout=)
      allow(http).to receive(:request).and_return(value)
    end
  end

  def exchange(http:, **options)
    AgentHarness.exchange_refresh_token(
      :gemini,
      credential_path: credential_path,
      expected_generation: generation,
      client_id: "explicit-client.apps.googleusercontent.com",
      clock: clock,
      http_factory: class_double(Net::HTTP, new: http),
      **options
    )
  end

  it "advertises only the implemented Gemini exchange capability" do
    expect(AgentHarness.auth_capabilities(:gemini)).to eq(
      auth_type: :oauth,
      auth_url: false,
      exchange_code: false,
      refresh: false,
      exchange: true
    )
    expect(AgentHarness.exchange_refresh_token_supported?(:gemini)).to be true
    expect(AgentHarness.exchange_refresh_token_supported?(:cursor)).to be false
  end

  it "returns token-free metadata for the explicitly selected native credential" do
    metadata = AgentHarness.credential_metadata(:gemini, credential_path: credential_path)

    expect(metadata).to eq(
      provider: :gemini,
      expires_at: Time.at(1_700_000_000).utc,
      expired: true,
      refreshable: true,
      generation: generation
    )
    expect(metadata.to_s).not_to include("old-access", "selected-refresh")
  end

  it "posts only explicitly selected refresh material and client identity" do
    http = http_returning(response)
    expect(http).to receive(:request) do |request|
      expect(request.uri.to_s).to eq("https://oauth2.googleapis.com/token")
      expect(URI.decode_www_form(request.body).to_h).to eq(
        "grant_type" => "refresh_token",
        "refresh_token" => "selected-refresh",
        "client_id" => "explicit-client.apps.googleusercontent.com"
      )
      response
    end

    exchange(http: http)
  end

  it "atomically persists and returns the native Gemini shape with epoch-millisecond expiry" do
    result = exchange(http: http_returning(response))
    expected = {
      access_token: "new-access",
      refresh_token: "rotated-refresh",
      scope: "openid email profile",
      token_type: "Bearer",
      expiry_date: 1_800_003_600_000
    }

    expect(result.fetch(:credentials)).to eq(expected)
    expect(result.fetch(:expires_at)).to eq(Time.at(1_800_003_600).utc)
    expect(result.fetch(:generation)).to match(/\A[0-9a-f]{64}\z/)
    expect(JSON.parse(File.read(credential_path))).to eq(expected.transform_keys(&:to_s))
  end

  it "preserves the reusable refresh token and native optional fields when Google omits them" do
    body = {"access_token" => "new-access", "expires_in" => 1800}

    result = exchange(http: http_returning(response(body: body)))

    expect(result.dig(:credentials, :refresh_token)).to eq("selected-refresh")
    expect(result.dig(:credentials, :scope)).to eq("openid email")
    expect(result.dig(:credentials, :token_type)).to eq("Bearer")
  end

  it "rejects missing explicit selection and client contracts before transport" do
    aggregate_failures do
      expect { AgentHarness.exchange_refresh_token(:gemini) }.to raise_error(ArgumentError, /credential_path/)
      expect {
        AgentHarness.exchange_refresh_token(:gemini, credential_path: credential_path,
          expected_generation: generation, client_id: "")
      }.to raise_error(ArgumentError, /client_id/)
    end
  end

  it "rejects stale generations without changing prior material" do
    bytes = File.binread(credential_path)

    expect {
      AgentHarness.exchange_refresh_token(:gemini, credential_path: credential_path,
        expected_generation: "0" * 64, client_id: "explicit-client.apps.googleusercontent.com")
    }.to raise_error(AgentHarness::AuthenticationError) { |error|
      expect(error.error_code).to eq(:concurrent_update)
    }
    expect(File.binread(credential_path)).to eq(bytes)
  end

  it "restores an in-place write that enters immediately before the rename" do
    newer = original.merge("refresh_token" => "newer-refresh")
    newer_bytes = JSON.generate(newer)
    original_rename = File.method(:rename)
    injected = false
    allow(File).to receive(:rename).and_call_original
    allow(File).to receive(:rename) do |source, destination|
      if !injected && File.basename(source).start_with?(".oauth_creds") &&
          !File.basename(source).start_with?(".oauth_creds_snapshot")
        injected = true
        File.write(credential_path, newer_bytes)
      end
      original_rename.call(source, destination)
    end

    expect { exchange(http: http_returning(response)) }
      .to raise_error(AgentHarness::AuthenticationError) { |error|
        expect(error.error_code).to eq(:concurrent_update)
      }
    expect(injected).to be(true)
    expect(File.binread(credential_path)).to eq(newer_bytes)
  end

  it "classifies revoked or reused Google grants without leaking provider content or mutation" do
    bytes = File.binread(credential_path)
    provider_body = {"error" => "invalid_grant", "error_description" => "secret provider detail"}

    expect { exchange(http: http_returning(response(status: 400, body: provider_body))) }
      .to raise_error(AgentHarness::AuthenticationError) { |error|
        expect(error.error_code).to eq(:invalid_refresh_token)
        expect(error.message).not_to include("secret", "selected-refresh")
        expect(error.context).to eq(status: 400)
      }
    expect(File.binread(credential_path)).to eq(bytes)
  end

  it "classifies malformed success replies without changing prior material" do
    bytes = File.binread(credential_path)

    expect { exchange(http: http_returning(response(body: {"expires_in" => 3600}))) }
      .to raise_error(AgentHarness::CredentialRefreshError) { |error|
        expect(error.error_category).to eq(:malformed_response)
        expect(error.error_code).to eq(:malformed_token_response)
      }
    expect(File.binread(credential_path)).to eq(bytes)
  end

  it "uses one bounded attempt and reports redacted retryable transport failures" do
    http = http_returning(response)
    expect(http).to receive(:request).once.and_raise(Net::ReadTimeout, "secret transport detail")

    expect { exchange(http: http, timeout: 1) }
      .to raise_error(AgentHarness::CredentialRefreshError) { |error|
        expect(error.error_code).to eq(:transport_failure)
        expect(error.retryable).to be true
        expect(error.message).not_to include("secret")
      }
  end

  it "rejects invalid deadlines before provider traffic" do
    aggregate_failures do
      [0, -1, 61, Float::INFINITY, Float::NAN, nil, "10"].each do |timeout|
        expect {
          AgentHarness.exchange_refresh_token(:gemini, credential_path: credential_path,
            expected_generation: generation, client_id: "client", timeout: timeout)
        }.to raise_error(ArgumentError, /timeout must be greater than zero and at most 60 seconds/)
      end
    end
  end
end
