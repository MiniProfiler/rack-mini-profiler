# frozen_string_literal: true

require "rack/mock"
require "mini_profiler/agent/report"

describe Rack::MiniProfiler do
  before { described_class.reset_config }

  let(:config) { described_class.config }
  let(:calls) { [] }
  let(:application) do
    lambda do |env|
      calls << env
      described_class.record_sql("SELECT * FROM books WHERE id = 42", 3)
      [200, { Rack::CONTENT_TYPE => "text/plain" }, ["app response"]]
    end
  end
  let(:app) { described_class.new(application) }
  let(:storage) { app.config.storage_instance }
  let(:results) { "/mini-profiler-resources/results" }
  let(:agent) { { "HTTP_X_RACK_MINI_PROFILER" => "agent" } }
  let(:xhr) { { "HTTP_X_REQUESTED_WITH" => "XMLHttpRequest" } }

  # Supply the raw query so malformed and duplicate selectors reach the middleware intact.
  def request(url, headers = {}, method: "GET", input: "", **extra)
    path, _, query = url.partition("?")
    env = Rack::MockRequest.env_for(path, method: method, input: input)
    env["QUERY_STRING"] = query
    Rack::MockResponse.new(*app.call(env.merge(headers).merge(extra)))
  end

  def expect_report(response, status = 200)
    expect(response.status).to eq(status)
    expect(response[Rack::CACHE_CONTROL]).to eq("no-store")
    expect(response["x-content-type-options"]).to eq("nosniff")
    expect(response["referrer-policy"]).to eq("no-referrer")
    expect(response["x-frame-options"]).to eq("SAMEORIGIN")
    expect(response["x-miniprofiler-ids"]).to be_nil
    expect(response["x-miniprofiler-report"]).to eq(status == 200 ? "1" : "error")
    type = status == 200 ? "markdown" : "plain"
    expect(response[Rack::CONTENT_TYPE]).to eq("text/#{type}; charset=utf-8")
    expect(response.body).not_to include("app response")
  end

  describe "live requests" do
    it "saves one page without touching the badge and links to high for the same capture" do
      expect(storage).not_to receive(:set_unviewed)
      expect(storage).not_to receive(:get_unviewed_ids)
      response = request("/books?pp=agent&agent_detail=summary&token=private")
      expect_report(response)
      expect(response.body).to start_with("GET /books 200 ")
      expect(response.body).not_to include("private")
      id = response["x-miniprofiler-agent-id"]
      expect(storage.load(id)[:response_status]).to eq(200)
      more = "#{results}?id=#{id}&format=md&detail=high"
      expect(response.body.strip).to end_with("More: #{more}")
      high = request(more)
      expect_report(high)
      expect(high.body.lines.first).to eq(response.body.lines.first)
      expect(high.body).to include("SELECT * FROM books WHERE id = 42")
      expect(high.body).not_to include("More:")
      expect(calls.size).to eq(1)
    end

    it "uses headers without changing application params or reading a POST body" do
      response =
        request(
          "/books?detail=summary",
          agent.merge("HTTP_X_RACK_MINI_PROFILER_DETAIL" => "high"),
          method: "POST",
          input: "pp=skip",
        )
      expect_report(response)
      expect(response.body).to start_with("POST /books 200 ")
      expect(response.body).to include("SQL coverage:")
      expect(calls.first["QUERY_STRING"]).to eq("detail=summary")
      expect(calls.first["rack.input"].read).to eq("pp=skip")
    end

    it "decodes the configured action, ignoring legacy substring actions and inherited flamegraphs" do
      config.profile_parameter = "profile"
      config.base_url_path = "/custom"
      headers = { "SCRIPT_NAME" => "/mount/", "HTTP_REFERER" => "/?pp=async-flamegraph" }
      response =
        request(
          "/books?%70rofile=%61gent&xprofile=help&xprofile=disable&xprofile=skip&xprofile=no-backtrace",
          headers,
        )
      expect_report(response)
      expect(response.body).to include("More: /mount/custom/results?id=")
      expect(response["set-cookie"].to_s).to include("__profilin")
      expect(CGI.unescape(response["set-cookie"].to_s)).not_to include("bt=", "dp=")
      expect(request("/books?pp=agent").body).to eq("app response")
    end

    it "does not build cross-origin or unsafe follow-up links" do
      [
        "//other.host",
        '/\\evil',
        "/mounted?x",
        "https://other.host",
        "/" + "x" * 30_000,
      ].each do |mount|
        response = request("/?pp=agent", "SCRIPT_NAME" => mount, "HTTP_HOST" => "untrusted.test")
        expect_report(response)
        expect(response.body).not_to include("More:")
      end
    end

    it "keeps legacy behavior for lookalikes, conflicting or malformed selectors and HEAD" do
      %w[
        otherpp=agent
        pp=agentic
        x=pp=agent
        pp=agent&pp=agent
        pp=unknown&pp=agent
        pp=agent&pp=%GG
        agent_detail=high
      ].each { |query| expect(request("/books?#{query}").body).to eq("app response") }
      expect(request("/books?pp=unknown", agent).body).to eq("app response")
      expect(request("/books?pp=agent", "HTTP_X_RACK_MINI_PROFILER" => "unknown").body).to eq(
        "app response",
      )
      expect(request("/books?pp=help", agent).body).to include("MiniProfiler Help", "agent_detail")
      expect(request("/books", "HTTP_ACCEPT" => "text/markdown").body).to eq("app response")
      expect(request("/books", agent, method: "HEAD")["x-miniprofiler-report"]).to be_nil
      expect(request("/rack-mini-profiler/requests", agent).body).to include(
        "Rack::MiniProfiler Requests",
      )
      expect(request("/mini-profiler-resources/settings", agent)[Rack::CONTENT_TYPE]).to eq(
        "application/json",
      )
    end

    it "accepts matching actions and uses only the winning detail level, defaulting invalid values" do
      expect(request("/?pp=agent&agent_detail=high", agent).body).to include("SQL coverage:")
      allow(described_class::Agent::Report).to receive(:new).and_call_original
      %w[
        detail=high
        agent_detail=HIGH
        agent_detail=
        agent_detail=high&agent_detail=high
      ].each { |query| expect_report(request("/?pp=agent&#{query}", xhr)) }
      ["", "invalid", "high, high"].each do |value|
        expect_report(
          request("/?pp=agent&agent_detail=high", "HTTP_X_RACK_MINI_PROFILER_DETAIL" => value),
        )
      end
      expect(described_class::Agent::Report).to have_received(:new)
        .with(anything, detail: "default", more: anything)
        .exactly(7)
        .times
      expect_report(
        request("/?pp=agent&agent_detail=high", "HTTP_X_RACK_MINI_PROFILER_DETAIL" => "summary"),
      )
      expect(described_class::Agent::Report).to have_received(:new).with(
        anything,
        detail: "summary",
        more: anything,
      )
    end

    it "respects skip paths, pre-authorization, session disable and global disable" do
      config.skip_paths = ["/skip"]
      config.pre_authorize_cb = ->(env) { env["PATH_INFO"] != "/denied" }
      expect(storage).not_to receive(:save)
      expect(request("/skip", agent).body).to eq("app response")
      expect(request("/denied", agent).body).to eq("app response")
      expect(request("/books", agent.merge("HTTP_COOKIE" => "__profilin=dp%3Dt")).body).to eq(
        "app response",
      )
      config.enabled = false
      expect(request("/books?otherpp=enable", agent).body).to eq("app response")
      expect(config.enabled).to be(false)
    end

    it "requires both the authorization cookie and post-app authorization, and honors discard" do
      config.authorization_mode = :allow_authorized
      allow(application).to receive(:call).and_wrap_original do |original, env|
        described_class.authorize_request unless env["PATH_INFO"] == "/denied"
        described_class.discard_results if env["PATH_INFO"] == "/discard"
        original.call(env)
      end
      initial = request("/books", agent)
      expect(initial.body).to eq("app response")
      headers = agent.merge("HTTP_COOKIE" => Array(initial["set-cookie"]).first.split(";").first)
      expect(request("/denied", headers).body).to eq("app response")
      expect(request("/discard", headers).body).to eq("app response")
      response = request("/books", headers)
      expect_report(response)
      url = "#{results}?id=#{response["x-miniprofiler-agent-id"]}&format=md"
      expect(request(url).body).to eq("app response")
      expect_report(request(url, headers))
    end

    it "closes without enumeration, reports non-success statuses and replaces app headers" do
      [302, 404, 500].each do |status|
        body = instance_double(IO)
        expect(body).not_to receive(:each)
        expect(body).to receive(:close).once
        headers = {
          "location" => "/secret",
          "set-cookie" => "app=private",
          "content-encoding" => "gzip",
          Rack::CONTENT_LENGTH => "7",
        }
        allow(application).to receive(:call).and_return([status, headers, body])
        response = request("/books", agent)
        expect_report(response)
        expect(response.body).to start_with("GET /books #{status} ")
        expect(response["location"]).to be_nil
        expect(response["content-encoding"]).to be_nil
        expect(response[Rack::CONTENT_LENGTH]).not_to eq("7")
        expect(response["set-cookie"].to_s).not_to include("app=private")
      end
    end

    it "passes upgrades, hijacks and callable-only bodies through untouched" do
      body = instance_double(IO, close: nil)
      expect(body).not_to receive(:close)
      [
        [101, {}, body],
        [200, { "UpGrAde" => "ws" }, body],
        [200, { "RACK.Hijack" => true }, body],
        [200, {}, ->(_) {}],
        [200, {}, body],
      ].each do |triple|
        triple[1].freeze
        allow(application).to receive(:call).and_return(triple)
        env = Rack::MockRequest.env_for("/?pp=agent")
        env["rack.hijack_io"] = Object.new if triple == [200, {}, body]
        expect(app.call(env)).to eq(triple)
      end
    end

    it "propagates exceptions and does not classify renderer errors as storage failures" do
      expect(config.storage_failure).not_to receive(:call)
      allow(application).to receive(:call).and_raise("application")
      expect { request("/", agent) }.to raise_error("application")
      body = instance_double(IO)
      expect(body).to receive(:close).once
      allow(application).to receive(:call).and_return([200, {}, body])
      allow(described_class::Agent::Report).to receive(:new).and_raise("renderer")
      expect { request("/", agent) }.to raise_error("renderer")
    end

    it "renders from memory without an ID or link on save failure" do
      allow(storage).to receive(:save).and_raise("storage secret")
      expect(config.storage_failure).to receive(:call).with(an_instance_of(RuntimeError))
      response = request("/", agent)
      expect_report(response)
      expect(response["x-miniprofiler-agent-id"]).to be_nil
      expect(response.body).not_to include("More:", "storage secret")
    end

    it "enforces a positive operator limit, returning the saved ID and JSON fallback on overflow" do
      expect(config.agent_high_max_bytes).to eq(33_554_432)
      [nil, 0, -1, 1.5, "10"].each do |value|
        expect { config.agent_high_max_bytes = value }.to raise_error(ArgumentError)
      end
      expect { described_class.new(application, agent_high_max_bytes: 0) }.to raise_error(
        ArgumentError,
      )
      config.agent_high_max_bytes = 10
      response = request("/?pp=agent&agent_detail=high&agent_high_max_bytes=99999")
      expect_report(response, 422)
      id = response["x-miniprofiler-agent-id"]
      expect(response.body).to include("10 bytes", "#{results}?id=#{id}&format=json")
      expect(response.body).not_to include("SELECT")
      expect(storage.load(id)).not_to be_nil
      expect_report(request("/", agent))
    end
  end

  describe "stored results" do
    let(:id) { request("/books")["x-miniprofiler-ids"].split(",").first }
    let(:url) { "#{results}?id=#{id}" }

    it "negotiates exact media types, with explicit formats taking precedence" do
      response =
        request(url, "HTTP_ACCEPT" => "TeXt/MarkDown", "HTTP_X_RACK_MINI_PROFILER_DETAIL" => "high")
      expect_report(response)
      expect(response["vary"]).to eq("Accept, X-Requested-With")
      expect(response.body).not_to include("SQL coverage:")
      expect_report(request("#{url}&fo%72mat=md", "HTTP_ACCEPT" => "application/json"))
      [
        request(url, "HTTP_ACCEPT" => "APPLICATION/JSON"),
        request("#{url}&format=json&detail=no&detail=high", "HTTP_ACCEPT" => "text/markdown"),
      ].each do |json|
        expect(json.status).to eq(200)
        expect(json[Rack::CONTENT_TYPE]).to eq("application/json")
        expect(json[Rack::CACHE_CONTROL]).to eq("no-store")
        expect(json["x-content-type-options"]).to eq("nosniff")
        expect(json["x-miniprofiler-report"]).to be_nil
        expect(JSON.parse(json.body)).to include("id" => id, "response_status" => 200)
      end
      expect(calls.size).to eq(1)
    end

    it "keeps HTML and XHR fallback for non-explicit Accept values" do
      ["*/*", "text/markdown; q=1", "text/markdown,application/json", "text/html"].each do |accept|
        html = request(url, "HTTP_ACCEPT" => accept)
        expect(html[Rack::CONTENT_TYPE]).to eq("text/html")
        expect(html["vary"]).to eq("Accept, X-Requested-With")
        json = request(url, xhr.merge("HTTP_ACCEPT" => accept))
        expect(json[Rack::CONTENT_TYPE]).to eq("application/json")
        expect(json["vary"]).to eq("Accept, X-Requested-With")
      end
    end

    it "leaves timing and viewing state untouched until the browser posts client timings" do
      page = storage.load(id)
      expect(storage).to receive(:save).once.and_call_original
      expect(storage).to receive(:set_viewed).once.and_call_original
      expect_report(request("#{url}&format=md"))
      request("#{url}&format=json")
      expect(page[:has_user_viewed]).to be(false)
      expect(page[:client_timings]).to be_nil
      expect(storage.get_unviewed_ids(page[:user])).to eq([id])
      form =
        Rack::Utils.build_nested_query(
          clientPerformance: {
            timing: {
              navigationStart: "10",
            },
            navigation: {
              redirect_count: "2",
            },
          },
        )
      headers =
        xhr.merge(
          "HTTP_ACCEPT" => "application/json",
          "CONTENT_TYPE" => "application/x-www-form-urlencoded",
        )
      response = request(url, headers, method: "POST", input: form)
      expect(JSON.parse(response.body)["client_timings"]["redirect_count"]).to eq("2")
      expect(page[:has_user_viewed]).to be(true)
      expect(storage.get_unviewed_ids(page[:user])).to be_empty
    end

    it "lets other users read a shared result but only the owner change its viewing state" do
      owner = "198.51.100.1"
      id = request("/books", "REMOTE_ADDR" => owner)["x-miniprofiler-ids"].split(",").first
      url = "#{results}?id=#{id}"
      page = storage.load(id)
      form =
        Rack::Utils.build_nested_query(
          clientPerformance: {
            timing: {
              navigationStart: "10",
            },
            navigation: {
              redirect_count: "2",
            },
          },
        )
      headers =
        xhr.merge(
          "HTTP_ACCEPT" => "application/json",
          "CONTENT_TYPE" => "application/x-www-form-urlencoded",
        )

      other =
        request(url, headers, :method => "POST", :input => form, "REMOTE_ADDR" => "203.0.113.9")
      expect(other.status).to eq(200)
      expect(JSON.parse(other.body)).to include("id" => id, "client_timings" => nil)
      expect(request(url, "REMOTE_ADDR" => "203.0.113.9").status).to eq(200)
      expect(page[:has_user_viewed]).to be(false)
      expect(storage.get_unviewed_ids(owner)).to eq([id])

      mine = request(url, headers, :method => "POST", :input => form, "REMOTE_ADDR" => owner)
      expect(JSON.parse(mine.body)["client_timings"]["redirect_count"]).to eq("2")
      expect(page[:has_user_viewed]).to be(true)
      expect(storage.get_unviewed_ids(owner)).to be_empty
    end

    it "stores identities that cannot own a profile without an owner" do
      [Object.new, "Jos\xC3\xA9".b, " "].each do |user|
        page = Rack::MiniProfiler::TimerStruct::Page.new(Rack::MockRequest.env_for("/"))
        page[:user] = user
        restored = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(page.to_storage_json)
        expect(Rack::MiniProfiler::TimerStruct::Page.owner(restored[:user])).to be_nil
      end
      page = Rack::MiniProfiler::TimerStruct::Page.new(Rack::MockRequest.env_for("/"))
      page[:user] = "José"
      restored = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(page.to_storage_json)
      expect(restored[:user]).to eq("José")
    end

    it "generates unpredictable hex profile IDs" do
      expect(id).to match(/\A\h{26}\z/)
      expect(described_class.generate_id).not_to eq(described_class.generate_id)
    end

    it "rejects invalid selectors before loading or reflecting input" do
      expect(storage).not_to receive(:load)
      expect(storage).not_to receive(:load_snapshot)
      [
        "format=md",
        "format=md&id=",
        "format=md&id=#{"x" * 129}",
        "format=json&id=a%0A",
        "format=md&id=x&id=y",
        "id=x&format=md&format=md",
        "id=x&format=private",
        "id=x&format=md&group=",
        "id=x&format=json&group=a&group=b",
        "id=x&format=md&detail=HIGH",
        "id=x&format=md&detail=high&detail=high",
        "id=x&format=md&detail=",
        "id=x&format=md&group=%FF",
        "id=x&format=md&group=%XX",
      ].each do |query|
        response = request("#{results}?#{query}")
        expect_report(response, 400)
        expect(response.body).not_to include("private")
      end
    end

    it "does not treat explicit format selectors on other verbs as reads or browser posts" do
      %w[POST PUT HEAD].each do |method|
        response = request("#{results}?%66ormat=md&id=x", xhr, method: method)
        expect_report(response, 405)
        expect(response["allow"]).to eq("GET")
        expect(response.body).to be_empty if method == "HEAD"
      end
    end

    it "returns private errors on misses and storage failures without setting viewed" do
      expect(storage).not_to receive(:set_viewed)
      expect(storage).not_to receive(:save)
      expect_report(request("#{results}?format=json&id=missing"), 404)
      expect_report(request("#{results}?format=md&id=missing&group=g"), 404)
      allow(storage).to receive(:load).and_raise("database secret")
      expect(config.storage_failure).to receive(:call).with(an_instance_of(RuntimeError))
      response = request("#{results}?id=missing", "HTTP_ACCEPT" => "text/markdown")
      expect_report(response, 503)
      expect(response.body).not_to include("database secret", "missing")
      expect(response["vary"]).to eq("Accept, X-Requested-With")
      expect(calls).to be_empty
    end

    it "returns 404 for an expired report without marking it viewed" do
      page = storage.load(id)
      clock_travel(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 86_401) do
        storage.cleanup_cache
      end
      expect(storage.get_unviewed_ids(page[:user])).to be_empty
      expect(storage).not_to receive(:set_viewed)
      expect_report(request("#{url}&format=md"), 404)
      expect(calls.size).to eq(1)
    end

    it "can read restored pages lacking response status" do
      page = storage.load(id)
      page.attributes.delete(:response_status)
      storage.save(described_class::TimerStruct::Page.from_storage_json(page.to_storage_json))
      response = request("#{url}&format=md")
      expect_report(response)
      expect(response.body).to start_with("GET /books ? ")
    end

    it "reports possible N+1s from stored timers and leaves raw JSON unchanged" do
      page = described_class::TimerStruct::Page.new(Rack::MockRequest.env_for("/latest"))
      page[:response_status] = 200
      page[:has_user_viewed] = true
      action = page.root.add_child("Executing action: latest")
      render = action.add_child("Rendering: layouts/application")

      add =
        lambda do |timer, query, ms|
          event = timer.add_sql(query, ms, page, nil, true)
          event[:start_milliseconds] = page[:sql_count]
        end
      17.times { |i| add.call(action, "SELECT * FROM books WHERE id = #{i}", 2) }
      16.times { |i| add.call(render, "SELECT * FROM authors WHERE id = #{i}", 1.5) }
      5.times { |i| add.call(render, "SELECT * FROM comments WHERE book_id = #{i}", 1) }
      30.times { |i| add.call(page.root, "SELECT id FROM other_table_#{i}", 0.5) }
      wide = "SELECT #{(1..20).map { |i| "wide_column_#{i}" }.join(", ")} FROM records WHERE id = ?"
      add.call(page.root, wide, 80)
      render.record_time(80)
      action.record_time(150)
      page.root.record_time(300)
      storage.save(page)

      url = "#{results}?id=#{page[:id]}"
      stored = page.to_storage_json
      browser = JSON.parse(request(url, xhr).body)
      expect(browser.fetch("n_plus_one").map { |entry| entry["queries"].size }).to eq([17, 16, 5])

      ["", "&detail=summary"].each do |suffix|
        response = request("#{url}&format=md#{suffix}")
        expect_report(response)
        findings = response.body.partition("## Timers").first
        expect(findings).to include(
          "## Possible N+1s",
          "#1",
          "#2",
          "#3",
          "latest",
          "layouts/application",
        )
        expect(findings).to match(/q1 17x .*FROM books/)
        expect(findings).to match(/q2 16x .*FROM authors/)
        expect(findings).to match(/q3 5x .*FROM comments/)
        expect(response.body).to include("FROM records")
        expect(response.body).not_to include("wide_column_")
      end

      high = request("#{url}&format=md&detail=high")
      expect_report(high)
      qids = high.body.scan(/^### SQL \d+ (q\d+) /).flatten
      expect(qids.size).to eq(69)
      expect(qids.uniq).to eq((1..34).map { |i| "q#{i}" })
      expect(high.body).to include(wide)
      expect(JSON.parse(request("#{url}&format=json").body)).not_to have_key("n_plus_one")
      expect(storage.load(page[:id]).to_storage_json).to eq(stored)
    end

    it "preserves the encoded group and status for redacted snapshots and JSON fallback" do
      config.snapshot_every_n_requests = 1
      config.pre_authorize_cb = ->(env) { env["PATH_INFO"] != "/books" }
      expect(request("/books", agent).body).to eq("app response")
      page = storage.fetch_snapshots_group("GET /books").first
      group = "GET /books & other"
      storage.push_snapshot(page, group, config)
      base = "#{results}?id=#{page[:id]}&format=md&group=#{URI.encode_www_form_component(group)}"
      response = request(base)
      expect_report(response)
      expect(response.body).to start_with("GET /books 200 ")
      more = response.body.lines.last.chomp.delete_prefix("More: ")
      expect(URI.decode_www_form(URI.parse(more).query).to_h["group"]).to eq(group)
      high = request(more)
      expect_report(high)
      expect(high.body).to include("SQL unavailable")
      expect(high.body).not_to include("id = 42")
      config.agent_high_max_bytes = 1
      overflow = request(more)
      expect_report(overflow, 422)
      expect(overflow.body).to include(
        "format=json",
        "group=#{URI.encode_www_form_component(group)}",
      )
      expect(calls.size).to eq(1)
    end
  end
end
