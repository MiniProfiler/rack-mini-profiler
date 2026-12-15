# frozen_string_literal: true

require "rack/mock"

describe Rack::MiniProfiler, "#inject_profiler" do
  before do
    described_class.reset_config
    described_class.config.storage_failure = ->(error) { raise error }
  end

  after { described_class.reset_config }

  let(:html) { ['<base href="https://other.example/">', "<body></body>"] }
  let(:version) { described_class::ASSET_VERSION }

  def profile_response(env = {})
    profiler =
      described_class.new(
        lambda { |_env| [200, { Rack::CONTENT_TYPE => "text/html" }, html.map(&:dup)] },
      )
    Rack::MockRequest.new(profiler).get("https://app.example:8443/page", env)
  end

  def profile_script(env = {})
    profile_response(env).body.scan(/([a-z-]+)="([^"]*)"/).to_h
  end

  it "skips script injection on base-tag pages unless public_origin is configured" do
    warnings = []
    described_class.config.logger = double(warn: nil)
    allow(described_class.config.logger).to receive(:warn) { |msg| warnings << msg }

    response =
      profile_response(
        "REMOTE_ADDR" => "127.0.0.1",
        "HTTP_X_FORWARDED_HOST" => "evil.example",
        "HTTP_X_FORWARDED_PROTO" => "https",
      )
    expect(response.body).not_to include("<script")
    expect(warnings.last).to include("public_origin")
  end

  it "handles empty and tiny fragments without crashing and detects multi-chunk base tags" do
    html.replace(["", "\n", "<", "!", "DOCTYPE html><body></body>"])
    expect(profile_script["data-path"]).to eq("/mini-profiler-resources/")

    html.replace(["<", "b", "a", "s", "e", ' href="https://other.example/">', "<body></body>"])
    expect(profile_response.body).not_to include("<script")

    described_class.config.public_origin = "https://app.example:8443"
    expect(profile_script["data-path"]).to eq("https://app.example:8443/mini-profiler-resources/")
  end

  it "scans all fragments before rendering and injects only once at the final closing tag" do
    html.replace(["<!-- </body> -->", '<base href="https://other.example/"><body></body>'])
    expect(profile_response.body).not_to include("<script")

    described_class.config.public_origin = "https://app.example:8443"
    body = profile_response.body
    expect(body.scan("<script ").length).to eq(1)
    expect(body).to include('data-path="https://app.example:8443/mini-profiler-resources/"')
    expect(body).to start_with("<!-- </body> -->")
  end

  it "qualifies the script, stylesheet and API path with a configured public_origin even when the base tag spans fragments" do
    html.replace(["<head><Ba", 'Se href="//other.example/"></head>', "<body></body>"])
    described_class.config.public_origin = "https://app.example:8443"
    described_class.config.base_url_path = "/tools/mp/"
    described_class.config.content_security_policy_nonce = "nonce123"
    path = "https://app.example:8443/mounted/tools/mp/"
    expect(
      profile_script(
        "SCRIPT_NAME" => "/mounted",
        "HTTP_HOST" => "evil.example",
        "REMOTE_ADDR" => "127.0.0.1",
        "HTTP_X_FORWARDED_HOST" => "evil.example",
      ),
    ).to include(
      "src" => "#{path}includes.js?v=#{version}",
      "data-css-url" => "#{path}includes.css?v=#{version}",
      "data-path" => path,
      "nonce" => "nonce123",
    )
  end

  it "keeps root-relative URLs on ordinary pages even when a fragment ends with a lone angle bracket" do
    html.replace(%w[<div>hello< /div><body></body>])
    expect(profile_script["data-path"]).to eq("/mini-profiler-resources/")
  end

  it "respects asset hosts but resolves root-relative assets and results on the configured public_origin" do
    described_class.config.public_origin = "https://app.example:8443"
    assets_url =
      lambda do |name, _version, _env|
        name.end_with?(".js") ? "https://cdn.example/mp.js" : "/assets/mp.css"
      end
    described_class.config.merge!(assets_url: assets_url)
    expect(profile_script).to include(
      "src" => "https://cdn.example/mp.js",
      "data-css-url" => "https://app.example:8443/assets/mp.css",
      "data-path" => "https://app.example:8443/mini-profiler-resources/",
    )
  end

  it "matches an allowlist of origins using forwarded headers only behind a trusted proxy" do
    described_class.config.public_origin = %w[https://app.example:8443 https://public.example]
    headers = { "HTTP_X_FORWARDED_HOST" => "public.example", "HTTP_X_FORWARDED_PROTO" => "https" }
    expect(profile_script(headers.merge("REMOTE_ADDR" => "127.0.0.1"))["data-path"]).to eq(
      "https://public.example/mini-profiler-resources/",
    )
    expect(profile_script(headers.merge("REMOTE_ADDR" => "203.0.113.1"))["data-path"]).to eq(
      "https://app.example:8443/mini-profiler-resources/",
    )

    spoofed = {
      "REMOTE_ADDR" => "127.0.0.1",
      "HTTP_X_FORWARDED_HOST" => "evil.example",
      "HTTP_X_FORWARDED_PROTO" => "https",
    }
    expect(profile_response(spoofed).body).not_to include("<script")
  end

  it "validates origins returned by a public_origin callback" do
    described_class.config.public_origin = ->(_env) { "https://app.example:8443" }
    expect(profile_script["data-path"]).to eq("https://app.example:8443/mini-profiler-resources/")

    described_class.config.public_origin = ->(_env) { 'https://bad.example" onload="alert(1)' }
    expect(profile_response.body).not_to include("<script")
  end

  it "does not interpolate an invalid Host header into the script" do
    described_class.config.public_origin = ["https://app.example:8443"]
    script = profile_script("HTTP_HOST" => 'bad.example" onload="alert(1)')
    expect(script).not_to have_key("onload")
    expect(script["src"]).to be_nil.or start_with("https://app.example:8443/")
  end

  it "HTML-escapes script tag attributes including html_safe buffers and avoids chained placeholder expansion" do
    html.replace(["<body></body>"])
    safe_string =
      Class.new(String) do
        def html_safe?
          true
        end
      end
    described_class.config.html_container = safe_string.new('div[data-role="app"]')
    described_class.config.toggle_shortcut = "{cspNonce}"
    described_class.config.content_security_policy_nonce = ->(_env, _headers) do
      safe_string.new('n" onfocus="alert(1)')
    end

    body = profile_response.body
    expect(body).not_to include('onfocus="alert(1)"')
    expect(body).to include('nonce="n&quot; onfocus=&quot;alert(1)"')
    expect(body).to include('data-html-container="div[data-role=&quot;app&quot;]"')
    expect(body).to include('data-toggle-shortcut="{cspNonce}"')
  end

  it "skips script injection for unsafe SCRIPT_NAME values" do
    html.replace(["<body></body>"])
    [
      '/x" onfocus="alert(1)',
      "//evil.example",
      '/\\evil.example',
      "/a/../b",
      "/%2e%2e/evil",
      "/a/%2e%2e//evil",
      "https://evil.example",
      "javascript:alert(1)",
    ].each do |mount|
      response = profile_response("SCRIPT_NAME" => mount)
      expect(response.body).not_to include("<script"),
      "expected #{mount.inspect} to skip script injection"
    end
  end

  it "rejects unsafe assets_url values and falls back to default local assets" do
    html.replace(["<body></body>"])
    described_class.config.merge!(
      assets_url: ->(name, _version, _env) do
        if name.end_with?(".js")
          '/assets/bad" onload="alert(1)'
        else
          'https://cdn.example/x.css" onload="alert(1)'
        end
      end,
    )
    script = profile_script
    expect(script["src"]).to eq("/mini-profiler-resources/includes.js?v=#{version}")
    expect(script["data-css-url"]).to eq("/mini-profiler-resources/includes.css?v=#{version}")
    expect(script).not_to have_key("onload")
  end
end
