# frozen_string_literal: true

require "rack/mock"
require "tmpdir"

describe Rack::MiniProfiler, "#profile_memory_async" do
  before do
    described_class.reset_config
    config.enable_advanced_debugging_tools = true
    config.user_provider = ->(env) { env["user"] || "alice" }
    config.storage_failure = ->(error) { raise error }
    stub_const(
      "MemoryProfiler",
      Module.new do
        def self.report(_options)
          yield
          self
        end

        def self.pretty_print(io, **_options)
          io.puts "private allocation data"
        end
      end,
    )
  end

  after { described_class.reset_config }

  let(:config) { described_class.config }
  let(:calls) { [] }
  let(:application) do
    lambda do |env|
      calls << env
      described_class.authorize_request if env["admin"]
      described_class.discard_results if env["discard"]
      [201, { Rack::CONTENT_TYPE => "application/json", "x-app" => "original" }, ['{"ok":true}']]
    end
  end
  let(:profiler) { described_class.new(application) }
  let(:request) { Rack::MockRequest.new(profiler) }
  let(:capture) { { "HTTP_X_RACK_MINI_PROFILER" => "async-profile-memory" } }
  let(:header) { "X-MiniProfiler-Memory-Path" }
  let(:url) { "/orders?pp=async-profile-memory" }

  it "preserves the POST and links to a GET-only report without replaying the app" do
    config.base_url_path = "/custom"
    config.profile_parameter = "debug"
    mounted = Rack::MockRequest.new(Rack::URLMap.new("/app" => profiler))
    response = mounted.post("/app/orders?debug=async-profile-memory", input: "order=42")
    expect(response.status).to eq(201)
    expect(response.media_type).to eq("application/json")
    expect(response["x-app"]).to eq("original")
    expect(response.body).to eq('{"ok":true}')
    expect(calls.first["rack.input"].read).to eq("order=42")
    id = response["X-MiniProfiler-Ids"].split(",").first
    path = response[header]
    expect(path).to eq("/app/custom/memory?id=#{id}")
    report = mounted.get(path)
    expect(report.status).to eq(200)
    expect(report.media_type).to eq("text/plain")
    expect(report[Rack::CACHE_CONTROL]).to eq("no-store")
    expect(report["x-content-type-options"]).to eq("nosniff")
    expect(report.body).to include("private allocation data")
    expect(mounted.post(path).status).to eq(405)
    expect(mounted.get("#{path}&id=other").status).to eq(400)
    expect(calls.length).to eq(1)
  end

  it "retains the report after viewing and re-saving a FileStore profile but keeps it out of all result formats" do
    Dir.mktmpdir do |dir|
      config.storage = described_class::FileStore
      config.storage_options = { path: dir }
      response = request.get("/books", capture)
      path = response["X-MiniProfiler-Results-Path"]
      ["", "&format=json", "&format=md&detail=high"].each do |suffix|
        result = request.get(path + suffix)
        expect(result.status).to eq(200)
        expect(result.body).not_to include("private allocation data")
      end
      expect(JSON.parse(request.get("#{path}&format=json").body)["has_memory_report"]).to be(true)
      expect(request.get(response[header]).body).to include("private allocation data")
    end
  end

  it "requires the profiling cookie and app authorization, respects discard, and checks ownership on read" do
    config.authorization_mode = :allow_authorized
    first = request.get(url, "admin" => true)
    expect(first[header]).to be_nil
    cookies = { "HTTP_COOKIE" => Array(first["set-cookie"]).first.split(";").first }
    expect(request.get(url, cookies)[header]).to be_nil
    admin = cookies.merge("admin" => true)
    expect(request.get(url, admin.merge("discard" => true))[header]).to be_nil
    path = request.get(url, admin)[header]
    expect(request.get(path, cookies).body).to include("private allocation data")
    expect(request.get(path, cookies.merge("user" => "bob")).status).to eq(404)
    expect(request.get(path).body).not_to include("private allocation data")
    config.enable_advanced_debugging_tools = false
    expect(request.get(path, cookies).body).not_to include("private allocation data")
  end

  it "only captures an explicit, unambiguous request with advanced tools enabled" do
    expect(MemoryProfiler).not_to receive(:report)
    request.get("/ordinary", "HTTP_REFERER" => url)
    request.head(url)
    request.get("/?otherpp=async-profile-memory")
    request.get("/?pp=async-profile-memory&pp=async-profile-memory")
    request.get("/?pp=async-profile-memory-extra")
    request.get("/?pp=results", capture)
    request.get("/rack-mini-profiler/requests", capture)
    request.get(url, "HTTP_COOKIE" => "__profilin=dp%3Dt")
    config.enable_advanced_debugging_tools = false
    response = request.post(url)
    expect(response.body).to eq('{"ok":true}')
    expect(response[header]).to be_nil
  end

  it "never replays a fully hijacked request that returns no response" do
    expect(application).to receive(:call).once do |env|
      env["rack.hijack_io"] = Object.new
      nil
    end
    expect(profiler.call(Rack::MockRequest.env_for(url))).to be_nil
  end

  it "leaves HTML streams and redirects untouched, including body ownership" do
    body = instance_double(IO)
    expect(body).not_to receive(:each)
    expect(body).not_to receive(:close)
    [200, 303].each do |status|
      headers = { Rack::CONTENT_TYPE => "text/html" }
      headers["location"] = "/next" if status == 303
      allow(application).to receive(:call).and_return([status, headers, body])
      returned_status, returned_headers, returned_body =
        profiler.call(Rack::MockRequest.env_for(url))
      expect(returned_status).to eq(status)
      expect(returned_headers["location"]).to eq("/next") if status == 303
      expect(returned_headers["x-miniprofiler-memory-path"]).to include("/memory?id=")
      expect(returned_body).to equal(body)
    end
  end

  it "does not advertise missing, oversized or unsaved reports" do
    allow(MemoryProfiler).to receive(:pretty_print) { |io, **| io.puts("x" * (512 * 1024 + 1)) }
    expect(request.get(url)[header]).to be_nil
    allow(MemoryProfiler).to receive(:pretty_print).and_call_original
    allow(profiler.config.storage_instance).to receive(:save).and_raise("storage unavailable")
    expect(config.storage_failure).to receive(:call).with(an_instance_of(RuntimeError))
    expect(request.get(url)[header]).to be_nil
    hide_const("MemoryProfiler")
    response = request.post(url)
    expect(response[header]).to be_nil
    expect(response.body).to eq('{"ok":true}')
    expect(calls.size).to eq(3)
  end

  it "passes through file filters and limits async report rows" do
    expect(MemoryProfiler).to receive(:report)
      .with({ allow_files: "app|lib", ignore_files: "spec", top: 100 })
      .once
      .and_call_original
    response =
      request.get(
        "#{url}&memory_profiler_allow_files=app%7Clib&memory_profiler_ignore_files=spec&memory_profiler_top=999",
      )
    expect(response[header]).not_to be_nil
    expect(request.get("/?pp=profile-memory&memory_profiler_top=bad").status).to eq(400)
    ["top=bad", "allow_files=%5B", "ignore_files[]=app"].each do |option|
      response = request.get("#{url}&memory_profiler_#{option}")
      expect(response.body).to eq('{"ok":true}')
      expect(response[header]).to be_nil
    end
  end

  it "skips tracing on oversized filters and malformed nested options without replaying requests" do
    expect(MemoryProfiler).not_to receive(:report)
    [
      "memory_profiler_allow_files=#{"x" * (described_class::MemoryReport::MAX_PATTERN_BYTES + 1)}",
      "memory_profiler_allow_files[path]=app&memory_profiler_allow_files[]=lib",
    ].each do |option|
      response = request.post("#{url}&#{option}")
      expect(response.status).to eq(201)
      expect(response.body).to eq('{"ok":true}')
      expect(response[header]).to be_nil
    end
    expect(calls.size).to eq(2)
  end

  it "does not save reports without a usable owner or issue links for failed writes" do
    storage = profiler.config.storage_instance
    expect(storage).to receive(:save).once.and_return(false)
    ["", "   ", "\xFF".b, "alice"].each do |user|
      response = request.post(url, "user" => user)
      expect(response.status).to eq(201)
      expect(response[header]).to be_nil
    end
  end

  it "handles missing reports and storage read failures without replaying the request" do
    path = request.post(url)[header]
    expect(request.get("#{path}missing").status).to eq(404)
    expect(request.head(path).status).to eq(405)
    expect(profiler.config.storage_instance).to receive(:load).and_raise("unavailable")
    expect(config.storage_failure).to receive(:call).with(an_instance_of(RuntimeError))
    expect(request.get(path).status).to eq(503)
    expect(calls.length).to eq(1)
  end

  it "never replays a request on setup, collection or formatting failures" do
    allow(MemoryProfiler).to receive(:report).and_raise("setup")
    expect(request.post(url).body).to eq('{"ok":true}')
    allow(MemoryProfiler).to receive(:report) { |*, &block|
      block.call
      raise "collection"
    }
    expect(request.post(url).body).to eq('{"ok":true}')
    allow(MemoryProfiler).to receive(:report).and_call_original
    allow(MemoryProfiler).to receive(:pretty_print).and_raise("formatting")
    expect(request.post(url).body).to eq('{"ok":true}')
    expect(calls.size).to eq(3)
  end

  it "does not start a second process-wide capture while another request is profiling" do
    started = Queue.new
    release = Queue.new
    other =
      described_class.new(
        lambda do |_env|
          started << true
          release.pop(timeout: 5)
          [200, {}, ["ok"]]
        end,
      )
    expect(MemoryProfiler).to receive(:report).once.and_call_original
    worker = Thread.new { Rack::MockRequest.new(other).get(url) }
    begin
      expect(started.pop(timeout: 5)).to be(true)
      response = request.post(url)
      expect(response.body).to eq('{"ok":true}')
      expect(response[header]).to be_nil
      expect(request.get("/?pp=profile-memory").status).to eq(503)
    ensure
      release << true
      worker.join
    end
    expect(worker.value[header]).not_to be_nil
  end

  it "propagates application exceptions and releases the process lock" do
    expect(application).to receive(:call).once.and_raise(ArgumentError, "app error")
    expect { request.post(url) }.to raise_error(ArgumentError, "app error")
    second = described_class.new(->(_env) { [200, {}, ["ok"]] })
    expect(Rack::MockRequest.new(second).get(url)[header]).not_to be_nil
  end
end
