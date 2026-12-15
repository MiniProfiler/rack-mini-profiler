# frozen_string_literal: true

require "rack/mock"

describe Rack::MiniProfiler, "#serve_flamegraphs" do
  before do
    described_class.reset_config
    config.base_url_path = "/tools/mp/"
    config.user_provider = ->(env) { env.fetch("user", "alice") }
    stub_const(
      "StackProf",
      Module.new do
        def self.run(**)
          yield
          { samples: 1, frames: { "private_frame" => {} } }
        end
      end,
    )
  end

  after { described_class.reset_config }

  let(:config) { described_class.config }
  let(:app) do
    lambda do |env|
      described_class.authorize_request if env["admin"]
      [200, { Rack::CONTENT_TYPE => "text/html" }, [+"<body>app</body>"]]
    end
  end
  let(:request) { Rack::MockRequest.new(Rack::URLMap.new("/app" => described_class.new(app))) }
  let(:history) { "/app/tools/mp/flamegraphs" }
  let(:capture) { { "HTTP_X_RACK_MINI_PROFILER" => "async-flamegraph" } }

  it "links to saved graphs even after viewing the profile, without exposing the payload or query string" do
    response = request.post("/app/orders?token=secret", capture)
    expect(response.body).to include('data-flamegraphs-supported="true"')
    path = response["X-MiniProfiler-Flamegraph-Path"]
    request.get(response["X-MiniProfiler-Results-Path"])
    request.get("/app/direct?pp=flamegraph")
    request.get("/app/ordinary")
    request.get("/app/other", capture.merge("user" => "bob"))
    result = request.get(history)
    expect(result.status).to eq(200)
    expect(result[Rack::CACHE_CONTROL]).to eq("no-store")
    expect(result.body).to include("/orders", "POST", File.basename(path))
    %w[secret private_frame /direct /ordinary /other].each do |text|
      expect(result.body).not_to include(text)
    end
    expect(request.get(path).body).to include("private_frame")
    expect(request.get(history, "user" => "").body).not_to include("/orders")
  end

  it "filters by literal, case-insensitive path before limiting to the newest 100" do
    request.get("/app/Old.v1?pp=async-flamegraph")
    storage = config.storage_instance
    rows = storage.flamegraphs("alice")
    rows.concat(
      101.times.map do |i|
        rows.first.merge(
          id: "new#{i}",
          path: "/recent/#{i}/",
          started_at: rows.first[:started_at] + i + 1,
        )
      end,
    )
    allow(storage).to receive(:flamegraphs).and_return(rows)
    list = request.get(history).body
    expect(list).not_to include("/Old.v1")
    expect(list).not_to include("/recent/0/")
    expect(list.index("/recent/100/")).to be < list.index("/recent/1/")
    matches = request.get("#{history}?q=old.").body
    expect(matches).to include("/Old.v1")
    expect(matches).not_to include("/recent/")
    expect(request.get("#{history}?q=.%2A").body).not_to include("/Old.v1")
  end

  it "escapes the search and stored path, rejects bad input and serves GET only" do
    request.get("/app/order", capture.merge("PATH_INFO" => "/app/<script>alert(1)</script>"))
    html = request.get("#{history}?q=%3Cscript%3E").body
    expect(html).to include("&lt;script&gt;alert(1)&lt;/script&gt;")
    expect(html).not_to include("<script>")
    expect(request.get("#{history}?q=%FF").status).to eq(400)
    expect(request.get("#{history}?q=a&q=b").status).to eq(400)
    expect(request.post(history).status).to eq(405)
  end

  it "searches the mount root as / and passes the configured nonce to the stylesheet" do
    config.content_security_policy_nonce = "style-nonce"
    response = request.get("/app", capture)
    result = request.get("#{history}?q=%2F")
    expect(result.body).to include(
      File.basename(response["X-MiniProfiler-Flamegraph-Path"]),
      'nonce="style-nonce"',
    )
  end

  it "does not look up a missing or malformed identity and handles storage errors" do
    request.get("/app/orders", capture)
    expect(config.storage_instance).to receive(:flamegraphs)
      .once
      .with("alice")
      .and_raise("unavailable")
    expect(config.storage_failure).to receive(:call).once.with(an_instance_of(RuntimeError))
    expect(request.get(history, "user" => "\xFF").status).to eq(200)
    expect(request.get(history).status).to eq(503)
  end

  it "requires pre-authorization and a valid cookie without refreshing it" do
    config.authorization_mode = :allow_authorized
    login = request.get("/app/login", "admin" => true)
    cookie = { "HTTP_COOKIE" => Array(login["set-cookie"]).first.split(";").first }
    request.get("/app/private", capture.merge(cookie).merge("admin" => true))
    expect(request.get(history).body).not_to include("/private")
    authorized = request.get(history, cookie)
    expect(authorized.body).to include("/private")
    expect(authorized["set-cookie"]).to be_nil
    config.pre_authorize_cb = ->(_env) { false }
    expect(request.get(history, cookie).body).not_to include("/private")
  end

  it "hides the link for unsupported stores without disabling direct graph links" do
    config.storage = Class.new(described_class::MemoryStore) { undef_method :flamegraphs }
    result = request.get("/app/orders", capture)
    expect(result.body).to include('data-flamegraphs-supported="false"')
    expect(request.get(history).status).to eq(404)
    expect(request.get(result["X-MiniProfiler-Flamegraph-Path"]).status).to eq(200)
  end
end
