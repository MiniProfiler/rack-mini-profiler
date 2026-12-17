# frozen_string_literal: true

require "rack/mock"

describe Rack::MiniProfiler do
  before do
    described_class.reset_config
    config.user_provider = ->(_env) { "tester" }
  end
  after { described_class.reset_config }

  let(:config) { described_class.config }
  let(:captures) { [] }
  let(:application) do
    lambda do |env|
      captures << described_class.current&.page_struct
      headers = { Rack::CONTENT_TYPE => "text/plain", Rack::CACHE_CONTROL => "public, max-age=60" }
      headers["x-frame-options"] = "DENY"
      [200, headers, [env["QUERY_STRING"]]]
    end
  end
  let(:profiler) { described_class.new(application) }
  let(:request) { Rack::MockRequest.new(profiler) }
  let(:store) { profiler.config.storage_instance }
  let(:base) { config.base_url_path }
  let(:xhr) { { "HTTP_X_REQUESTED_WITH" => "XMLHttpRequest" } }

  def snapshot_data(response)
    expect(response.status).to eq(200)
    JSON.parse(response.body[%r{id="snapshots-data">(.*?)</div>}m, 1])
  end

  def expect_profiler_headers(response, frame_options: "SAMEORIGIN")
    expect(response[Rack::CACHE_CONTROL].split(",").map(&:strip)).to include("no-store")
    expect(response["x-content-type-options"]).to eq("nosniff")
    expect(response["referrer-policy"]).to eq("no-referrer")
    expect(response["x-frame-options"]).to eq(frame_options)
    expect(response["content-security-policy"]).to be_nil
  end

  it "omits queries in new snapshots before the app runs without changing its query or normal profiles" do
    config.snapshot_every_n_requests = 1
    config.pre_authorize_cb = ->(_env) { false }
    query = "token=private&encoded=a%2Bb"
    response = request.get("/sample?#{query}")
    expect(response.body).to eq(query)
    page = captures.last
    expect(page[:name]).to eq("/sample")
    expect(page[:root][:name]).to end_with("/sample")
    expect(store.fetch_snapshots_group("GET /sample")).to eq([page])

    config.pre_authorize_cb = nil
    response = request.get("/sample?#{query}")
    normal = store.load(response["x-miniprofiler-ids"].split(",").first)
    expect(normal[:name]).to eq("/sample?#{query}")
    expect(normal[:root][:name]).to end_with("/sample?#{query}")
  end

  it "omits the query from the snapshot sent to the transport destination" do
    config.snapshot_every_n_requests = 1
    config.pre_authorize_cb = ->(_env) { false }
    config.snapshots_transport_destination_url = "https://example.com/collect"
    config.snapshots_transport_auth_key = "transport-key"
    config.snapshots_transport_gzip_requests = false
    transport = described_class::SnapshotsTransporter
    transporter = transport.new(config)
    allow(transporter).to receive(:start_thread)
    allow(transport).to receive(:transport) { |page| transporter.ship(page) }
    post =
      stub_request(:post, config.snapshots_transport_destination_url)
        .with do |req|
          page = JSON.parse(req.body).fetch("snapshots").fetch(0)
          expect(page.fetch("name")).to eq("/sample")
          expect(page.fetch("root").fetch("name")).to end_with("/sample")
          expect(req.body).not_to include("private")
          true
        end
        .to_return(status: 200)

    expect(request.get("/sample?token=private").body).to eq("token=private")
    transporter.flush_buffer
    expect(post).to have_been_requested.once
    expect(store.snapshots_overview).to be_empty
  end

  it "isolates snapshot rows with invalid bytes while preserving valid names, links and nested data" do
    group = "GET /café & </div>"
    valid_fields = { "clé" => ["<em>café</em>"] }
    page_type = described_class::TimerStruct::Page
    snapshot = page_type.new({})
    snapshot[:custom_fields] = valid_fields
    store.push_snapshot(snapshot, group, config)
    ["\xFF", "\xFF".b].each do |invalid|
      store.push_snapshot(page_type.new({}), "GET /bad#{invalid}", config)
      bad = page_type.new({})
      bad[:custom_fields] = { "nested" => [{ invalid => "value" }] }
      store.push_snapshot(bad, group, config)
    end
    bad = page_type.new({})
    bad[:custom_fields] = { "nested" => ["\xFF"] }
    store.push_snapshot(bad, group, config)

    overview = request.get("#{base}snapshots")
    expect(overview.body).not_to include(group)
    entries = snapshot_data(overview).fetch("list")
    expect(entries.map { |row| row.fetch("name") }).to eq([group])
    expect(entries.first.fetch("snapshots_count")).to eq(4)

    listing = request.get(entries.first.fetch("url"))
    expect(listing.body).not_to include("<em>café</em>", group)
    data = snapshot_data(listing)
    expect(data.fetch("group_name")).to eq(group)
    rows = data.fetch("list")
    expect(rows.map { |row| row.fetch("id") }).to eq([snapshot[:id]])
    expect(rows.first.fetch("custom_fields")).to eq(valid_fields)
    expect(request.get(rows.first.fetch("url")).status).to eq(200)
    expect(store.snapshots_group(group).length).to eq(4)
    expect(store.snapshots_overview.length).to eq(3)
  end

  it "rejects malformed snapshot group selectors without looking them up" do
    expect(store).not_to receive(:snapshots_group)
    %w[group_name=%FF group_name=%GG group_name[]=x group_name[a]=x&group_name[]=y].each do |query|
      env = Rack::MockRequest.env_for("#{base}snapshots", "QUERY_STRING" => query)
      response = Rack::MockResponse.new(*profiler.call(env))
      expect(response.status).to eq(400)
      expect_profiler_headers(response)
    end
  end

  it "sets headers only on dedicated responses and leaves static assets cacheable" do
    config.enable_advanced_debugging_tools = true
    page = request.get("/orders")
    id = page["x-miniprofiler-ids"].split(",").first
    profile = store.load(id)
    profile[:flamegraph] = { frames: {} }
    profile[:memory_report] = "allocation report"
    store.save(profile)

    [
      ["#{base}settings", 200],
      ["#{base}snapshots", 200],
      ["#{base}results?id=#{id}", 200],
      ["#{base}results?id=missing", 404],
      ["#{base}flamegraph?id=#{id}", 200],
      ["#{base}flamegraph?id=missing", 404],
      ["#{base}flamegraphs", 200],
      ["#{base}memory?id=#{id}", 200],
      ["#{base}memory?id=missing", 404],
      ["/rack-mini-profiler/requests", 200],
      ["/orders?pp=help", 200],
      ["/orders?pp=env", 200],
      ["/orders?pp=results", 200],
    ].each do |url, status|
      response = request.get(url)
      expect(response.status).to eq(status), url
      expect_profiler_headers(response)
    end
    response = request.post("#{base}settings")
    expect(response.status).to eq(403)
    expect_profiler_headers(response)
    response = request.post("#{base}results?id=#{id}", xhr)
    expect(response.media_type).to eq("application/json")
    expect(response["vary"]).to eq("Accept, X-Requested-With")
    expect(response["x-miniprofiler-report"]).to be_nil
    expect_profiler_headers(response)

    %w[includes.js speedscope/index.html].each do |asset|
      response = request.get("#{base}#{asset}")
      expect(response.status).to eq(200)
      expect(response[Rack::CACHE_CONTROL]).to eq("max-age=86400")
      expect(response["x-frame-options"]).to be_nil
    end
  end

  it "keeps the same-origin flamegraph viewer and the XHR report marker" do
    stub_const(
      "StackProf",
      Module.new do
        def self.run(**)
        end
      end,
    )
    allow(StackProf).to receive(:run).and_yield.and_return({ frames: {} })
    html = request.get("/orders?pp=flamegraph")
    expect(html.body).to include("#{base}speedscope/index.html#profileURL=")
    expect(html["x-miniprofiler-report"]).to be_nil
    expect(html["vary"]).to eq("Accept")
    expect_profiler_headers(html)

    json =
      request.get(
        "/orders?pp=flamegraph",
        "HTTP_ACCEPT" => "application/vnd.rack-mini-profiler+json",
      )
    expect(json.media_type).to eq("application/json")
    expect(json["x-miniprofiler-report"]).to eq("1")
    expect(json["vary"]).to eq("Accept")
    expect_profiler_headers(json)
  end

  it "keeps app and async headers intact and retains DENY on replacement reports" do
    config.disable_caching = false
    config.enable_advanced_debugging_tools = true
    allow(described_class::MemoryReport).to receive(:available?).and_return(false)
    %w[/orders /orders?pp=skip /orders?pp=async-profile-memory].each do |url|
      response = request.get(url)
      expect(response[Rack::CACHE_CONTROL]).to eq("public, max-age=60")
      expect(response["x-frame-options"]).to eq("DENY")
      expect(response["x-content-type-options"]).to be_nil
      expect(response["referrer-policy"]).to be_nil
      expect(response["x-miniprofiler-report"]).to be_nil
    end

    response = request.get("/orders?pp=profile-memory")
    expect(response.status).to eq(500)
    expect(response.body).to include("install the memory_profiler gem")
    expect(response["x-miniprofiler-report"]).to eq("1")
    expect_profiler_headers(response, frame_options: "DENY")
  end

  it "sends nosniff on static profiler assets and asset 404 responses" do
    ok = request.get("#{base}includes.js")
    expect(ok.status).to eq(200)
    expect(ok["x-content-type-options"]).to eq("nosniff")

    missing = request.get("#{base}does-not-exist.js")
    expect(missing.status).to eq(404)
    expect(missing["x-content-type-options"]).to eq("nosniff")
  end

  it "does not change profiler settings from substring pp= matches in other parameters" do
    disable = request.get("/search?q=pp=disable")
    expect(disable.status).to eq(200)
    expect(CGI.unescape(disable["set-cookie"].to_s)).not_to include("dp=t")

    backtrace = request.get("/search?q=pp=full-backtrace")
    expect(backtrace.status).to eq(200)
    expect(CGI.unescape(backtrace["set-cookie"].to_s)).not_to include("bt=1")
  end

  it "returns 400 for invalid UTF-8, malformed params, or bad multipart bodies on results and flamegraph endpoints" do
    env =
      Rack::MockRequest.env_for("#{base}results", method: "POST").merge(
        "QUERY_STRING" => "a=\xFF".dup,
      )
    status, headers, _body = profiler.call(env)
    expect(status).to eq(400)
    expect(headers["x-content-type-options"]).to eq("nosniff")

    multipart_env =
      Rack::MockRequest.env_for(
        "#{base}results",
        :method => "POST",
        "CONTENT_TYPE" => "multipart/form-data; boundary=abc",
        :input => "--abc\r\nContent-Disposition: form-data; name=\"id\"\r\n\r\ntruncated",
      )
    mp_status, mp_headers, _mp_body = profiler.call(multipart_env)
    expect(mp_status).to eq(400)
    expect(mp_headers["x-content-type-options"]).to eq("nosniff")

    fg_env = Rack::MockRequest.env_for("#{base}flamegraph").merge("QUERY_STRING" => "id[]=bad")
    fg_status, fg_headers, _fg_body = profiler.call(fg_env)
    expect(fg_status).to eq(400)
    expect(fg_headers["x-content-type-options"]).to eq("nosniff")
  end
end
