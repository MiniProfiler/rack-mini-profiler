# frozen_string_literal: true

require "rack"
require "rack/test"
require "tmpdir"

describe Rack::MiniProfiler do
  include Rack::Test::Methods

  def app
    @app ||=
      Rack::Builder
        .new do
          use Rack::MiniProfiler
          map "/path2/a" do
            run lambda { |env| [200, { Rack::CONTENT_TYPE => "text/html" }, +"<h1>path1</h1>"] }
          end
          map "/path1/a" do
            run lambda { |env| [200, { Rack::CONTENT_TYPE => "text/html" }, +"<h1>path2</h1>"] }
          end
          map "/cached-resource" do
            run lambda { |env|
                  ims = env["HTTP_IF_MODIFIED_SINCE"] || ""
                  if ims.size > 0
                    [304, { Rack::CONTENT_TYPE => "application/json" }, ""]
                  else
                    [
                      200,
                      {
                        Rack::CONTENT_TYPE => "application/json",
                        Rack::CACHE_CONTROL => "original-cache-control",
                      },
                      '{"name": "Ryan"}',
                    ]
                  end
                }
          end
          map "/post" do
            run lambda { |env| [302, { Rack::CONTENT_TYPE => "text/html" }, +"<h1>POST</h1>"] }
          end
          map "/html" do
            run lambda { |env|
                  [
                    200,
                    { Rack::CONTENT_TYPE => "text/html" },
                    +"<html><BODY><h1>Hi</h1></BODY>\n \t</html>",
                  ]
                }
          end
          map "/explicitly-allowed-html" do
            run lambda { |env|
                  Rack::MiniProfiler.authorize_request
                  [
                    200,
                    { Rack::CONTENT_TYPE => "text/html" },
                    +"<html><BODY><h1>Hi</h1></BODY>\n \t</html>",
                  ]
                }
          end
          map "/implicitbody" do
            run lambda { |env|
                  [200, { Rack::CONTENT_TYPE => "text/html" }, +"<html><h1>Hi</h1></html>"]
                }
          end
          map "/implicitbodyhtml" do
            run lambda { |env| [200, { Rack::CONTENT_TYPE => "text/html" }, +"<h1>Hi</h1>"] }
          end
          map "/db" do
            run lambda { |env|
                  ::Rack::MiniProfiler.record_sql("I want to be, in a db", 10)
                  [200, { Rack::CONTENT_TYPE => "text/html" }, +"<h1>Hi+db</h1>"]
                }
          end
          map "/3ms" do
            run lambda { |env|
                  sleep(0.003)
                  [200, { Rack::CONTENT_TYPE => "text/html" }, +"<h1>Hi</h1>"]
                }
          end
          map "/explicitly-allowed" do
            run lambda { |env|
                  Rack::MiniProfiler.authorize_request
                  [200, { Rack::CONTENT_TYPE => "text/html" }, +"<h1>path1</h1>"]
                }
          end
          map "/rails_engine" do
            run lambda { |env|
                  env["SCRIPT_NAME"] = "/rails_engine" # Rails engines do that
                  [200, { Rack::CONTENT_TYPE => "text/html" }, +"<html><h1>Hi</h1></html>"]
                }
          end
          map "/under_passenger" do
            run lambda { |env|
                  [
                    200,
                    { Rack::CONTENT_TYPE => "text/html" },
                    +"<html><h1>and I ride and I ride</h1></html>",
                  ]
                }
          end
          map "/create" do
            run lambda { |env|
                  [201, { Rack::CONTENT_TYPE => "text/html" }, +"<html><h1>success</h1></html>"]
                }
          end
          map "/notallowed" do
            run lambda { |env|
                  [
                    403,
                    { Rack::CONTENT_TYPE => "text/html" },
                    +"<html><h1>you are not allowed here</h1></html>",
                  ]
                }
          end
          map "/whoopsie-daisy" do
            run lambda { |env|
                  [
                    500,
                    { Rack::CONTENT_TYPE => "text/html" },
                    +"<html><h1>whoopsie daisy</h1></html>",
                  ]
                }
          end
          map "/test-snapshots-custom-fields" do
            run lambda { |env|
                  qp = Rack::Utils.parse_nested_query(env["QUERY_STRING"])
                  qp.each { |k, v| Rack::MiniProfiler.add_snapshot_custom_field(k, v) }
                  [
                    200,
                    { Rack::CONTENT_TYPE => "text/html" },
                    +"<html><h1>custom fields</h1></html>",
                  ]
                }
          end
        end
        .to_app
  end

  before { Rack::MiniProfiler.reset_config }

  describe "with a valid request" do
    before { get "/html" }

    it "returns 200" do
      expect(last_response).to be_ok
    end

    it "has the X-MiniProfiler-Ids header" do
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(true)
    end

    it "has only one X-MiniProfiler-Ids header" do
      h = last_response.headers["X-MiniProfiler-Ids"]
      ids = h.split(",")
      expect(ids.count).to eq(1)
    end

    it "has the JS in the body" do
      expect(last_response.body.include?("/mini-profiler-resources/includes.js")).to be(true)
    end

    it "has a functioning share link" do
      h = last_response.headers["X-MiniProfiler-Ids"]
      id = h.split(",")[0]
      get "/mini-profiler-resources/results?id=#{id}"
      expect(last_response).to be_ok
      data =
        last_response.body[
          %r{<script id="profiler-data" type="application/json">(.*?)</script>}m,
          1
        ]
      expect(JSON.parse(data)["id"]).to eq(id)
    end

    it "avoids xss attacks" do
      h = last_response.headers["X-MiniProfiler-Ids"]
      _id = h.split(",")[0]
      get "/mini-profiler-resources/results?id=%22%3E%3Cqss%3E"
      expect(last_response).not_to be_ok
      expect(last_response.body).not_to match(/<qss>/)
      expect(last_response.body).to match(/&lt;qss&gt;/)
    end
  end

  it "works with memory_profiler" do
    pid =
      fork do # Avoid loading the optional gem into the main process
        require "memory_profiler"

        Rack::MiniProfiler.config.enable_advanced_debugging_tools = true
        get "/html?pp=profile-memory"
        expect(last_response).to be_ok
        expect(last_response.body).to match(/allocated memory by gem/)
        expect(last_response.body).to match(/allocated memory by file/)
        expect(last_response.body).to match(/allocated memory by location/)
        expect(last_response.body).to match(/allocated memory by class/)
        expect(last_response.body).to match(/allocated objects by gem/)
        expect(last_response.body).to match(/allocated objects by file/)
        expect(last_response.body).to match(/allocated objects by location/)
        expect(last_response.body).to match(/allocated objects by class/)
        expect(last_response.body).to match(/retained objects by gem/)
        expect(last_response.body).to match(/retained objects by file/)
        expect(last_response.body).to match(/retained objects by location/)
        expect(last_response.body).to match(/retained objects by class/)
        expect(last_response.body).to match(/Allocated String Report/)
        expect(last_response.body).to match(/Retained String Report/)

        get "/cached-resource?pp=async-profile-memory"
        expect(last_response.body).to eq('{"name": "Ryan"}')
        get last_response.headers["X-MiniProfiler-Memory-Path"]
        expect(last_response).to be_ok
        expect(last_response.body).to include(
          "allocated memory by class",
          "retained objects by file",
        )
        expect(last_response.body).not_to include("String Report")

        # The gem already stops its own trace when the app raises. Don't stop
        # an independent ObjectSpace trace running in the same process.
        app = Rack::MiniProfiler.new(->(_env) { raise "app error" })
        ObjectSpace.trace_object_allocations_start
        begin
          %w[async-profile-memory profile-memory].each do |action|
            expect { Rack::MockRequest.new(app).get("/?pp=#{action}") }.to raise_error("app error")
            expect(ObjectSpace.allocation_generation(Object.new)).not_to be_nil
          end
        ensure
          ObjectSpace.trace_object_allocations_stop
        end

        app = Rack::MiniProfiler.new(->(_env) { throw :halt })
        catch(:halt) { Rack::MockRequest.new(app).get("/?pp=async-profile-memory") }
        expect(GC.enable).to be(false)
        ObjectSpace.trace_object_allocations_clear
        expect(ObjectSpace.allocation_generation(Object.new)).to be_nil
      end

    Process.wait(pid)
    expect($?.exitstatus).to eq(0)
  end

  it "works with async-flamegraph" do
    pid =
      fork do # Avoid polluting main process with stackprof
        require "stackprof"

        get "/html",
            nil,
            {
              "HTTP_X_RACK_MINI_PROFILER" => "flamegraph",
              "HTTP_ACCEPT" => "application/vnd.rack-mini-profiler+json",
            }
        expect(last_response.media_type).to eq("application/json")
        expect(last_response.headers["X-MiniProfiler-Report"]).to eq("1")
        expect(JSON.parse(last_response.body)).to include("samples", "frames")
        expect(last_response.headers["X-MiniProfiler-Ids"]).to be_nil

        # Should store flamegraph for ?pp=async-flamegraph
        get "/html?pp=async-flamegraph"
        expect(last_response).to be_ok
        id = last_response.headers["X-MiniProfiler-Ids"].split(",")[0]
        flamegraph_path = last_response.headers["X-MiniProfiler-Flamegraph-Path"]
        expect(flamegraph_path).to eq("/mini-profiler-resources/flamegraph?id=#{id}")
        get flamegraph_path
        expect(last_response).to be_ok
        expect(last_response.body).to include("var graph = {")

        # Should store flamegraph based on REFERER
        get "/html", nil, { "HTTP_REFERER" => "/origin?pp=async-flamegraph" }
        expect(last_response).to be_ok
        id = last_response.headers["X-MiniProfiler-Ids"].split(",")[0]
        get "/mini-profiler-resources/flamegraph?id=#{id}"
        expect(last_response).to be_ok
        expect(last_response.body).to include("<title>Rack::MiniProfiler Flamegraph</title>")
        expect(last_response.body).to include("var graph = {")

        # Should have correct iframe URL when the base URL changes
        get "/mini-profiler-resources/flamegraph?id=#{id}", nil, { "SCRIPT_NAME" => "/my/base/url" }
        expect(last_response).to be_ok
        expect(last_response.body).to include("<title>Rack::MiniProfiler Flamegraph</title>")
        expect(last_response.body).to include(
          'iframeUrl = "/my/base/url/mini-profiler-resources/speedscope/',
        )

        # Should reject invalid SCRIPT_NAME and escape CSP nonce in flamegraph HTML
        get "/mini-profiler-resources/flamegraph?id=#{id}",
            nil,
            { "SCRIPT_NAME" => "/x' + alert(1) + '" }
        expect(last_response.status).to eq(400)

        Rack::MiniProfiler.config.content_security_policy_nonce = ->(_env, _headers) do
          'n" onload="alert(1)'
        end
        get "/mini-profiler-resources/flamegraph?id=#{id}"
        expect(last_response).to be_ok
        expect(last_response.body).to include('nonce="n&quot; onload=&quot;alert(1)"')
        expect(last_response.body).not_to include('onload="alert(1)"')
        Rack::MiniProfiler.config.content_security_policy_nonce = nil

        # Should not store/return flamegraph for regular requests
        get "/html"
        expect(last_response).to be_ok
        id = last_response.headers["X-MiniProfiler-Ids"].split(",")[0]
        get "/mini-profiler-resources/flamegraph?id=#{id}"
        expect(last_response.status).to eq(404)
      end

    Process.wait(pid)
    expect($?.exitstatus).to eq(0)
  end

  describe "with an implicit body tag" do
    before { get "/implicitbody" }

    it "has the JS in the body" do
      expect(last_response.body.include?("/mini-profiler-resources/includes.js")).to be(true)
    end
  end

  describe "with implicit body and html tags" do
    before { get "/implicitbodyhtml" }

    it "does not include the JS in the body" do
      expect(last_response.body.include?("/mini-profiler-resources/includes.js")).to be(false)
    end
  end

  describe "frontend assets" do
    it "injects versioned URLs and serves the bundled script and stylesheet" do
      get "/html"
      html = last_response.body
      %w[js css].each do |extension|
        name = "includes.#{extension}"
        path = "/mini-profiler-resources/#{name}?v=#{Rack::MiniProfiler::ASSET_VERSION}"
        expect(html).to include(path)
        get path
        expect(last_response).to be_ok
        expect(last_response.body.b).to eq(
          File.binread(File.expand_path("../../lib/html/#{name}", __dir__)),
        )
      end
    end

    it "uses the Rails asset names and falls back to Rack for an unconfigured asset" do
      version = Rack::MiniProfiler::ASSET_VERSION
      # Configure the Rack callback without booting the optional Rails engine.
      assets_url =
        lambda do |name, digest, _env|
          "/assets/#{digest}/#{name}" if name == "rack-mini-profiler.js"
        end
      Rack::MiniProfiler.config.merge!(assets_url: assets_url)
      get "/html"
      expect(last_response.body).to include(%(src="/assets/#{version}/rack-mini-profiler.js"))
      expect(last_response.body).to include(
        %(data-css-url="/mini-profiler-resources/includes.css?v=#{version}"),
      )
    end
  end

  describe "with a SCRIPT_NAME" do
    before { get "/html", nil, "SCRIPT_NAME" => "/test" }

    it "has the JS in the body with the correct path" do
      expect(last_response.body.include?("/test/mini-profiler-resources/includes.js")).to be(true)
    end
  end

  describe "within a rails engine" do
    before { get "/rails_engine" }

    it "include the correct JS in the body" do
      expect(
        last_response.body.include?("/rails_engine/mini-profiler-resources/includes.js"),
      ).not_to be(true)
      expect(last_response.body.include?('src="/mini-profiler-resources/includes.js')).to be(true)
    end
  end

  describe "under passenger" do
    before { ENV["PASSENGER_BASE_URI"] = "/under_passenger" }

    after { ENV["PASSENGER_BASE_URI"] = nil }

    it "include the correct JS in the body" do
      get "/under_passenger"
      expect(
        last_response.body.include?('src="/under_passenger/mini-profiler-resources/includes.js'),
      ).to be(true)
    end
  end

  describe "configuration" do
    it "removes caching headers by default" do
      get "/cached-resource"
      expect(last_response.headers["X-MiniProfiler-Original-Cache-Control"]).to eq(
        "original-cache-control",
      )
      expect(last_response.headers["Cache-Control"]).to include("no-store")
    end

    it "does not store the original cache header if not set" do
      get "/html"
      expect(last_response.headers).to_not have_key("X-MiniProfiler-Original-Cache-Control")
    end

    it "strips if-modified-since on the way in" do
      old_time = 1_409_326_086
      get "/cached-resource", {}, "HTTP_IF_MODIFIED_SINCE" => old_time
      expect(last_response.status).to equal(200)
    end

    describe "with hotwire turbo drive support enabled" do
      before { Rack::MiniProfiler.config.enable_hotwire_turbo_drive_support = true }

      it "defines data-turbo-permanent as true" do
        get "/html"
        expect(last_response.body).to include('data-turbo-permanent="true"')
      end
    end

    describe "with css variables" do
      before do
        Rack::MiniProfiler.config.css_variables = {
          top_offset: "var(--header-offset)",
          badge_background: "#fff",
        }
      end

      after { Rack::MiniProfiler.config.css_variables = {} }

      it "passes them to the script as escaped JSON with CSS-style names" do
        get "/html"
        expect(last_response.body).to include(
          'data-css-variables="{&quot;top-offset&quot;:&quot;var(--header-offset)&quot;,&quot;badge-background&quot;:&quot;#fff&quot;}"',
        )
      end
    end

    describe "with caching re-enabled" do
      before :each do
        Rack::MiniProfiler.config.disable_caching = false
      end

      it "strips if-modified-since on the way in" do
        old_time = 1_409_326_086
        get "/cached-resource", {}, "HTTP_IF_MODIFIED_SINCE" => old_time
        expect(last_response.status).to equal(304)
      end

      it "leaves cache-control unchanged" do
        get "/cached-resource"
        expect(last_response.headers["X-MiniProfiler-Original-Cache-Control"]).to eq(
          "original-cache-control",
        )
        expect(last_response.headers["Cache-Control"]).to eq("original-cache-control")
      end
    end

    it "doesn't add MiniProfiler if the callback fails" do
      Rack::MiniProfiler.config.pre_authorize_cb = lambda { |env| false }
      get "/html"
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
    end

    it "skips paths listed" do
      Rack::MiniProfiler.config.skip_paths = %w[/path/ /path2/]
      get "/path2/a"
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
      get "/path1/a"
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(true)
    end

    it "skip_paths can contain regular expressions" do
      Rack::MiniProfiler.config.skip_paths = [/path[^1]/]
      get "/path2/a"
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
      get "/path1/a"
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(true)
    end

    it "disables default functionality" do
      Rack::MiniProfiler.config.enabled = false
      get "/html"
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
    end
  end

  def load_prof(response)
    id = response.headers["X-MiniProfiler-Ids"]
    id = id.split(",")[0]
    Rack::MiniProfiler.config.storage_instance.load(id)
  end

  describe "settings resource" do
    let(:config) { Rack::MiniProfiler.config }
    let(:path) { "#{config.base_url_path}settings" }
    let(:xhr) { { "HTTP_X_REQUESTED_WITH" => "XMLHttpRequest" } }

    it "returns the effective settings at the configured mount without applying query parameters" do
      config.base_url_path = "/profiler/"
      config.profile_parameter = "profile"
      config.enable_advanced_debugging_tools = true
      config.default_backtrace_level = :none
      get path, { enabled: "false" }, { "SCRIPT_NAME" => "/mounted" }
      expect(last_response).to be_ok
      expect(last_response.media_type).to eq("application/json")
      expect(last_response.headers[Rack::CACHE_CONTROL]).to eq("no-store")
      expect(JSON.parse(last_response.body)).to match(
        "globallyEnabled" => true,
        "enabled" => true,
        "backtrace" => "none",
        "advanced" => true,
        "parameter" => "profile",
        "scriptName" => "/mounted",
        "commands" => a_hash_including("skip", "async-flamegraph", "trace-exceptions"),
      )
    end

    it "omits unsafe SCRIPT_NAME values from settings as nil rather than root mount" do
      get path, {}, { "SCRIPT_NAME" => "//evil.example" }
      expect(last_response).to be_ok
      expect(JSON.parse(last_response.body)["scriptName"]).to be_nil
    end

    it "distinguishes global disablement from a session preference" do
      config.enabled = false
      get path
      expect(JSON.parse(last_response.body)).to include(
        "globallyEnabled" => false,
        "enabled" => false,
      )
    end

    it "persists independent settings across profiler and application requests" do
      post path, { enabled: "false" }, xhr
      expect(last_response).to be_ok
      expect(last_response.headers[Rack::CACHE_CONTROL]).to eq("no-store")
      expect(JSON.parse(last_response.body)).to eq(
        "globallyEnabled" => true,
        "enabled" => false,
        "backtrace" => "normal",
        "advanced" => false,
        "parameter" => "pp",
        "scriptName" => "",
      )
      expect(config.enabled).to be(true)
      get "/html"
      expect(last_response.headers["X-MiniProfiler-Ids"]).to be_nil

      post path, { backtrace: "none" }, xhr
      get path
      expect(JSON.parse(last_response.body)).to include("enabled" => false, "backtrace" => "none")
      post path, { enabled: "true" }, xhr
      get "/db"
      expect(load_prof(last_response)[:root][:sql_timings][0][:stack_trace_snippet]).to be_nil

      %w[full normal].each do |level|
        post path, { backtrace: level }, xhr
        get path
        expect(JSON.parse(last_response.body)).to include("enabled" => true, "backtrace" => level)
      end
      expect(config.default_backtrace_level).to eq(:normal)
    end

    it "cannot enable a globally disabled profiler" do
      config.enabled = false
      post path, { enabled: "true" }, xhr
      expect(JSON.parse(last_response.body)["enabled"]).to be(false)
      expect(config.enabled).to be(false)
    end

    it "rejects unsupported methods, non-XHR writes and non-form bodies" do
      put path, { enabled: "false" }, xhr
      expect(last_response.status).to eq(405)
      expect(last_response.headers["Allow"]).to eq("GET, POST")
      post path, { enabled: "false" }
      expect(last_response.status).to eq(403)
      post path, "enabled=false", xhr.merge("CONTENT_TYPE" => "text/plain")
      expect(last_response.status).to eq(415)
      get path
      expect(JSON.parse(last_response.body)["enabled"]).to be(true)
    end

    it "rejects missing, invalid, duplicate and mixed settings without writing cookies" do
      [
        "",
        "advanced=true",
        "enabled=1",
        "enabled=%ZZ",
        "enabled=%2",
        "backtrace=all",
        "enabled[]=false",
        "enabled=true&enabled=false",
        "enabled=false&backtrace=full",
      ].each do |body|
        post "#{path}?enabled=false", body, xhr
        expect(last_response.status).to eq(400)
        expect(last_response.headers[Rack::SET_COOKIE]).to be_nil
        expect(last_response.headers[Rack::CACHE_CONTROL]).to eq("no-store")
      end
    end

    it "respects pre-authorization for reads and writes" do
      config.pre_authorize_cb = ->(_env) { false }
      get path
      expect(last_response.status).to eq(404)
      post path, { enabled: "false" }, xhr
      expect(last_response.status).to eq(404)
    end

    it "does not overwrite newer session preferences when an unchanged request finishes" do
      post path, { backtrace: "full" }, xhr
      expect(last_response.headers[Rack::SET_COOKIE]).not_to be_nil
      get "/db"
      expect(last_response.headers[Rack::SET_COOKIE]).to be_nil
    end

    it "does not renew authorization when changing a preference during token rotation" do
      config.authorization_mode = :allow_authorized
      get "/explicitly-allowed-html"
      store = config.storage_instance
      original = store.allowed_tokens.first
      allow(store).to receive(:allowed_tokens).and_return(["current", original])
      post path, { backtrace: "full" }, xhr
      expect(last_response).to be_ok
      get path
      expect(JSON.parse(last_response.body)["backtrace"]).to eq("full")

      allow(store).to receive(:allowed_tokens).and_return(["current"])
      get path
      expect(last_response.status).to eq(404)
    end

    it "requires and retains the authorization cookie in allow_authorized mode" do
      config.authorization_mode = :allow_authorized
      get path
      expect(last_response.status).to eq(404)
      post path, { enabled: "false" }, xhr
      expect(last_response.status).to eq(404)

      get "/explicitly-allowed-html"
      post path, { enabled: "false" }, xhr
      expect(last_response).to be_ok
      get path
      expect(JSON.parse(last_response.body)["enabled"]).to be(false)
      post path, { enabled: "true" }, xhr
      get "/explicitly-allowed-html"
      expect(last_response.headers["X-MiniProfiler-Ids"]).not_to be_nil
    end
  end

  describe "special options" do
    it "omits db backtrace if requested" do
      get "/db?pp=no-backtrace"
      prof = load_prof(last_response)
      stack = prof[:root][:sql_timings][0][:stack_trace_snippet]
      expect(stack).to be_nil
    end

    context "when default_backtrace_level is :none" do
      before { Rack::MiniProfiler.config.default_backtrace_level = :none }

      def sql_stack
        load_prof(last_response)[:root][:sql_timings][0][:stack_trace_snippet]
      end

      it "omits db backtraces by default" do
        get "/db"
        expect(sql_stack).to be_nil
      end

      it "keeps pp=normal-backtrace sticky" do
        get "/db?pp=normal-backtrace"
        expect(sql_stack).not_to be_nil
        expect(last_response.headers[Rack::SET_COOKIE]).to include("bt%3D3")

        get "/db"
        expect(sql_stack).not_to be_nil

        get "/db?pp=no-backtrace"
        expect(sql_stack).to be_nil
        expect(last_response.headers[Rack::SET_COOKIE]).not_to include("bt%3D")

        get "/db"
        expect(sql_stack).to be_nil
      end
    end

    it "disables functionality if requested" do
      get "/html?pp=disable"
      expect(last_response.body).not_to include("/mini-profiler-resources/includes.js")
    end

    context "when disabled" do
      before(:each) do
        get "/html?pp=disable"
        get "/html"
        expect(last_response.body).not_to include("/mini-profiler-resources/includes.js")
      end

      it "re-enables functionality if requested" do
        get "/html?pp=enable"
        expect(last_response.body).to include("/mini-profiler-resources/includes.js")
      end

      it "does not re-enable functionality if not explicitly allowed" do
        Rack::MiniProfiler.config.authorization_mode = :allow_authorized
        get "/html?pp=enable"
        get "/html?pp=enable"
        expect(last_response.body).not_to include("/mini-profiler-resources/includes.js")
      end

      it "re-enabled functionality if explicitly allowed" do
        Rack::MiniProfiler.config.authorization_mode = :allow_authorized
        get "/explicitly-allowed-html?pp=enable"
        get "/explicitly-allowed-html?pp=enable"
        expect(last_response.body).to include("/mini-profiler-resources/includes.js")
      end
    end

    describe "env dump" do
      it "works when advanced tools are enabled" do
        Rack::MiniProfiler.config.enable_advanced_debugging_tools = true
        get "/html?pp=env"

        expect(last_response.body).to include("QUERY_STRING")
        expect(last_response.body).to include("HTTP_HOST")
      end

      it "works via HTTP header" do
        Rack::MiniProfiler.config.enable_advanced_debugging_tools = true
        get "/html", nil, { "HTTP_X_RACK_MINI_PROFILER" => "env" }

        expect(last_response.body).to include("QUERY_STRING")
        expect(last_response.body).to include("HTTP_HOST")
      end
    end
  end

  describe "POST followed by GET" do
    it "ends up with 2 ids" do
      post "/post"
      get "/html"

      ids = last_response.headers["X-MiniProfiler-Ids"]
      expect(ids.split(",").length).to eq(2)
    end
  end

  describe "middleware authorization_mode configuration" do
    let(:inner_app) do
      lambda do |env|
        Rack::MiniProfiler.authorize_request if env["PATH_INFO"] == "/explicitly-allowed"
        [200, { Rack::CONTENT_TYPE => "text/html" }, +"<html><body><h1>Hi</h1></body></html>"]
      end
    end

    [
      { authorization_mode: :whitelist },
      { authorization_mode: "whitelist" },
      { "authorization_mode" => "whitelist" },
    ].each do |opts|
      it "normalizes deprecated #{opts.inspect} and enforces authorization" do
        middleware = nil
        expect { middleware = Rack::MiniProfiler.new(inner_app, opts) }.to output(
          /deprecated/,
        ).to_stderr

        unauth = Rack::MockRequest.new(middleware).get("/html")
        expect(unauth.headers["X-MiniProfiler-Ids"]).to be_nil
        expect(unauth.body).not_to include("mini-profiler")

        first_auth = Rack::MockRequest.new(middleware).get("/explicitly-allowed")
        cookie = Array(first_auth.set_cookie_header).first.split(";").first
        second_auth =
          Rack::MockRequest.new(middleware).get("/explicitly-allowed", "HTTP_COOKIE" => cookie)
        expect(second_auth.headers["X-MiniProfiler-Ids"]).not_to be_nil
      end
    end

    it 'normalizes string "allow_authorized" without deprecation warning and enforces authorization' do
      middleware = nil
      expect {
        middleware = Rack::MiniProfiler.new(inner_app, authorization_mode: "allow_authorized")
      }.not_to output(/deprecat/i).to_stderr

      unauth = Rack::MockRequest.new(middleware).get("/html")
      expect(unauth.headers["X-MiniProfiler-Ids"]).to be_nil
      expect(unauth.body).not_to include("mini-profiler")

      forged =
        Rack::MockRequest.new(middleware).get("/html", "HTTP_COOKIE" => "__profilin=p=t,a=invalid")
      expect(forged.headers["X-MiniProfiler-Ids"]).to be_nil
    end

    it "rejects invalid authorization_mode passed via middleware hash" do
      expect { Rack::MiniProfiler.new(inner_app, authorization_mode: :bogus) }.to raise_error(
        ArgumentError,
      )
    end
  end

  describe "authorization mode :allow_authorized" do
    before { Rack::MiniProfiler.config.authorization_mode = :allow_authorized }

    it "bans requests that are not explicitly allowed" do
      get "/html"
      expect(last_response.headers["X-MiniProfiler-Ids"]).to be_nil
    end

    it "allows requests that are explicitly allowed" do
      get "/explicitly-allowed"
      # second time will ensure cookie is set
      # first time around there is no cookie, so no profiling
      get "/explicitly-allowed"
      expect(last_response.headers["X-MiniProfiler-Ids"]).not_to be_nil
    end

    describe "/rack-mini-profiler/requests" do
      let(:path) { "/rack-mini-profiler/requests" }
      let(:config) { Rack::MiniProfiler.config }

      it "shows unviewed results without renewing the cookie" do
        get "/explicitly-allowed"
        get "/explicitly-allowed"
        id = last_response.headers["X-MiniProfiler-Ids"].split(",").first
        get path
        expect(last_response.body).to include('id="mini-profiler"', id)
        expect(last_response.set_cookie_header).to be_nil
      end

      it "requires explicit authorization for a first visit, not just a true pre_authorize_cb result" do
        config.pre_authorize_cb =
          lambda do |env|
            Rack::MiniProfiler.authorize_request if env["PATH_INFO"] == path && env["app.admin"]
            true
          end
        get path
        expect(last_response.status).to eq(404)
        expect(last_response.set_cookie_header).to be_nil

        get path, {}, "app.admin" => true
        expect(last_response).to be_ok
        expect(last_response.body).to include('id="mini-profiler"')
        get "/mini-profiler-resources/includes.js"
        expect(last_response).to be_ok
      end

      it "respects pre-authorization denial even with a valid cookie" do
        get "/explicitly-allowed"
        config.pre_authorize_cb = ->(_env) { false }
        get path
        expect(last_response.status).to eq(404)
      end

      it "does not treat a viewer cookie as application authorization for debugging tools" do
        config.enable_advanced_debugging_tools = true
        get "/explicitly-allowed"
        get path, { pp: "env" }
        expect(last_response.body).not_to include("Rack Environment")
      end

      it "keeps the original token when re-enabling the viewer during token rotation" do
        get "/explicitly-allowed"
        post "/mini-profiler-resources/settings",
             { enabled: "false" },
             "HTTP_X_REQUESTED_WITH" => "XMLHttpRequest"
        get path
        expect(last_response.status).to eq(404)

        store = config.storage_instance
        original = store.allowed_tokens.first
        allow(store).to receive(:allowed_tokens).and_return(["current", original])
        get path, { pp: "enable" }
        expect(last_response.body).to include('id="mini-profiler"')
        get path
        expect(last_response).to be_ok
        allow(store).to receive(:allowed_tokens).and_return(["current"])
        get path
        expect(last_response.status).to eq(404)
      end
    end

    it "does not discard the authorization cookie when skipping a slow request" do
      Rack::MiniProfiler.config.skip_paths = ["/path2/"]
      get "/explicitly-allowed"
      authorization_cookie = last_response.set_cookie_header

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      allow(Process).to receive(:clock_gettime).and_return(start, start + 1)
      get "/path2/a", nil, { cookie: authorization_cookie }

      expect(last_response.set_cookie_header).to be_nil
    end

    it "does not discard the authorization cookie when serving a slow asset" do
      get "/explicitly-allowed"
      authorization_cookie = last_response.set_cookie_header

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      allow(Process).to receive(:clock_gettime).and_return(start, start + 1)
      get "/mini-profiler-resources/includes.js", nil, { cookie: authorization_cookie }

      expect(last_response).to be_ok
      expect(last_response.set_cookie_header).to be_nil
    end

    describe "per-request authorization for profiling actions" do
      before do
        Rack::MiniProfiler.config.enable_advanced_debugging_tools = true
        get "/explicitly-allowed"
      end

      it "requires per-request authorization for pp=profile-gc and skips analysis when unauthorized" do
        unauthorized_profiler = Rack::MiniProfiler::GCProfiler.new
        allow(Rack::MiniProfiler::GCProfiler).to receive(:new).and_return(
          unauthorized_profiler,
          Rack::MiniProfiler::GCProfiler.new,
        )
        expect(unauthorized_profiler).not_to receive(:diff_object_stats)
        expect(unauthorized_profiler).not_to receive(:analyze_strings)

        get "/notallowed?pp=profile-gc"
        expect(last_response.status).to eq(403)
        expect(last_response.body).to eq("<html><h1>you are not allowed here</h1></html>")
        expect(last_response.headers["X-MiniProfiler-Report"]).to be_nil
        expect(last_response["X-Content-Type-Options"]).to be_nil
        expect(last_response["Referrer-Policy"]).to be_nil
        expect(last_response["X-Frame-Options"]).to be_nil
        expect(GC.enable).to be(false)

        get "/explicitly-allowed?pp=profile-gc"
        expect(last_response.status).to eq(200)
        expect(last_response.headers["X-MiniProfiler-Report"]).to eq("1")
        expect(last_response[Rack::CACHE_CONTROL]).to eq("no-store")
        expect(last_response["X-Content-Type-Options"]).to eq("nosniff")
        expect(last_response["Referrer-Policy"]).to eq("no-referrer")
        expect(last_response["X-Frame-Options"]).to eq("SAMEORIGIN")
        expect(last_response[Rack::CONTENT_TYPE]).to include("text/plain")
        expect(last_response.body).to include(
          "ObjectSpace delta caused by request:",
          "String stats:",
        )
      end

      it "requires per-request authorization for pp=profile-memory" do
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

        allow(MemoryProfiler).to receive(:pretty_print).and_call_original
        get "/path1/a?pp=profile-memory"
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq("<h1>path2</h1>")
        expect(last_response.headers["X-MiniProfiler-Report"]).to be_nil
        expect(MemoryProfiler).not_to have_received(:pretty_print)

        get "/explicitly-allowed?pp=profile-memory"
        expect(last_response.status).to eq(200)
        expect(last_response.headers["X-MiniProfiler-Report"]).to eq("1")
        expect(last_response.body).to include("private allocation data")
      end

      it "does not call the app when tools are disabled, memory options are invalid, or memory capture is busy" do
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

        calls = 0
        middleware =
          Rack::MiniProfiler.new(
            lambda do |_env|
              calls += 1
              [200, { Rack::CONTENT_TYPE => "text/html" }, ["app body"]]
            end,
          )
        cookie_header = {
          "HTTP_COOKIE" => Array(last_response.set_cookie_header).first.split(";").first,
        }

        %i[allow_authorized allow_all].each do |mode|
          Rack::MiniProfiler.config.authorization_mode = mode
          headers = mode == :allow_authorized ? cookie_header : {}

          Rack::MiniProfiler.config.enable_advanced_debugging_tools = false
          %w[profile-gc profile-memory].each do |action|
            status, _, body = middleware.call(Rack::MockRequest.env_for("/a?pp=#{action}", headers))
            expect(status).to eq(200)
            expect(body.join).to eq(Rack::MiniProfiler.advanced_tools_message)
          end

          Rack::MiniProfiler.config.enable_advanced_debugging_tools = true
          status, _, body =
            middleware.call(
              Rack::MockRequest.env_for("/a?pp=profile-memory&memory_profiler_top=bad", headers),
            )
          expect(status).to eq(400)
          expect(body.join).to include("Invalid memory_profiler options")

          Rack::MiniProfiler::MemoryReport::LOCK.synchronize do
            status, _, body =
              middleware.call(Rack::MockRequest.env_for("/a?pp=profile-memory", headers))
            expect(status).to eq(503)
            expect(body.join).to include("Memory profiling is already in progress")
          end
        end

        expect(calls).to eq(0)
      end

      it "closes the response body exactly once across authorized and error paths in pp=profile-memory" do
        counting_body =
          Struct.new(:chunks, :closes) do
            def each(&block)
              chunks.each(&block)
            end

            def close
              self.closes += 1
            end
          end

        last_body = nil
        inner =
          lambda do |env|
            Rack::MiniProfiler.authorize_request if env["authorize"]
            last_body = counting_body.new(["app body"], 0)
            [200, { Rack::CONTENT_TYPE => "text/html" }, last_body]
          end
        middleware = Rack::MiniProfiler.new(inner)
        cookie_header = {
          "HTTP_COOKIE" => Array(last_response.set_cookie_header).first.split(";").first,
        }

        # Missing memory_profiler gem: unauthorized left open, authorized closed once
        _, _, body =
          middleware.call(Rack::MockRequest.env_for("/a?pp=profile-memory", cookie_header))
        expect(body).to equal(last_body)
        expect(last_body.closes).to eq(0)

        status, _, body =
          middleware.call(
            Rack::MockRequest.env_for(
              "/a?pp=profile-memory",
              cookie_header.merge("authorize" => true),
            ),
          )
        expect(status).to eq(500)
        expect(body.join).to include("Please install the memory_profiler gem")
        expect(last_body.closes).to eq(1)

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

        # Unauthorized capture: body left open for the Rack server
        _, _, body =
          middleware.call(Rack::MockRequest.env_for("/a?pp=profile-memory", cookie_header))
        expect(body).to equal(last_body)
        expect(last_body.closes).to eq(0)

        # Authorized normal capture: closed once
        status, _, body =
          middleware.call(
            Rack::MockRequest.env_for(
              "/a?pp=profile-memory",
              cookie_header.merge("authorize" => true),
            ),
          )
        expect(status).to eq(200)
        expect(last_body.closes).to eq(1)
        expect(body.join).to include("private allocation data")

        # Collection failure after app returns body: closed once
        allow(MemoryProfiler).to receive(:report) { |*, &block|
          block.call
          raise "collection boom"
        }
        expect {
          middleware.call(
            Rack::MockRequest.env_for(
              "/a?pp=profile-memory",
              cookie_header.merge("authorize" => true),
            ),
          )
        }.to raise_error("collection boom")
        expect(last_body.closes).to eq(1)

        # Authorized body is closed before collection, so its cleanup isn't counted as retained
        closes_at_collection = nil
        allow(MemoryProfiler).to receive(:report) { |*, &block|
          block.call
          closes_at_collection = last_body.closes
          MemoryProfiler
        }
        middleware.call(
          Rack::MockRequest.env_for(
            "/a?pp=profile-memory",
            cookie_header.merge("authorize" => true),
          ),
        )
        expect(closes_at_collection).to eq(1)

        # Collection failure on an unauthorized request still returns the app's body
        allow(MemoryProfiler).to receive(:report) { |*, &block|
          block.call
          raise "collection boom"
        }
        _, _, body =
          middleware.call(Rack::MockRequest.env_for("/a?pp=profile-memory", cookie_header))
        expect(body).to equal(last_body)
        expect(last_body.closes).to eq(0)
      end

      it "requires per-request authorization for the install memory_profiler message" do
        get "/notallowed?pp=profile-memory"
        expect(last_response.status).to eq(403)
        expect(last_response.body).to eq("<html><h1>you are not allowed here</h1></html>")
        expect(last_response.headers["X-MiniProfiler-Report"]).to be_nil

        get "/explicitly-allowed?pp=profile-memory"
        expect(last_response.status).to eq(500)
        expect(last_response.headers["X-MiniProfiler-Report"]).to eq("1")
        expect(last_response.body).to include("Please install the memory_profiler gem")
      end

      it "requires per-request authorization for the install stackprof message" do
        %w[flamegraph async-flamegraph].each do |action|
          get "/notallowed?pp=#{action}"
          expect(last_response.status).to eq(403)
          expect(last_response.body).to eq("<html><h1>you are not allowed here</h1></html>")
          expect(last_response.headers["X-MiniProfiler-Report"]).to be_nil
        end

        get "/explicitly-allowed?pp=flamegraph"
        expect(last_response.status).to eq(200)
        expect(last_response.headers["X-MiniProfiler-Report"]).to eq("1")
        expect(last_response.body).to include("Please install the stackprof gem")
      end

      it "requires per-request authorization for pp=flamegraph when StackProf is available" do
        stub_const(
          "StackProf",
          Module.new do
            def self.run(**_options)
              yield
              { samples: 1, frames: {} }
            end
          end,
        )

        get "/path1/a?pp=flamegraph"
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq("<h1>path2</h1>")
        expect(last_response.body).not_to include("Rack::MiniProfiler Flamegraph")
        expect(last_response.headers["X-MiniProfiler-Report"]).to be_nil

        get "/path1/a?pp=async-flamegraph"
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq("<h1>path2</h1>")
        expect(last_response.headers["X-MiniProfiler-Flamegraph-Path"]).to be_nil
        expect(last_response.headers["X-MiniProfiler-Ids"]).to be_nil

        get "/explicitly-allowed?pp=flamegraph"
        expect(last_response.status).to eq(200)
        expect(last_response.body).to include(
          "<title>Rack::MiniProfiler Flamegraph</title>",
          "var graph =",
        )
      end

      it "requires per-request authorization for pp=trace-exceptions" do
        get "/path1/a?pp=trace-exceptions"
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq("<h1>path2</h1>")
        expect(last_response.headers["X-MiniProfiler-Report"]).to be_nil

        get "/explicitly-allowed?pp=trace-exceptions"
        expect(last_response.status).to eq(200)
        expect(last_response.headers["X-MiniProfiler-Report"]).to eq("1")
        expect(last_response.body).to include("Exceptions raised during request")
      end

      it "does not re-enable a globally disabled profiler via pp=enable" do
        Rack::MiniProfiler.config.enabled = false

        get "/html?pp=enable"
        expect(Rack::MiniProfiler.config.enabled).to be(false)
        expect(last_response.status).to eq(200)
        expect(last_response.body).to eq("<html><BODY><h1>Hi</h1></BODY>\n \t</html>")
        expect(last_response.headers["X-MiniProfiler-Ids"]).to be_nil

        get "/explicitly-allowed-html?pp=enable"
        expect(Rack::MiniProfiler.config.enabled).to be(false)
        expect(last_response.status).to eq(200)
        expect(last_response.body).not_to include("/mini-profiler-resources/includes.js")
        expect(last_response.headers["X-MiniProfiler-Ids"]).to be_nil
      end
    end
  end

  describe "gc profiler" do
    it "returns a report" do
      get "/html?pp=profile-gc"
      expect(last_response[Rack::CONTENT_TYPE]).to include("text/plain")
    end

    it "returns a report when an HTTP header is used" do
      Rack::MiniProfiler.config.enable_advanced_debugging_tools = true
      get "/html", nil, { "HTTP_X_RACK_MINI_PROFILER" => "profile-gc" }
      expect(last_response.headers["X-MiniProfiler-Report"]).to eq("1")
      expect(last_response[Rack::CONTENT_TYPE]).to include("text/plain")
    end
  end

  describe "error handling when storage_instance fails to save" do
    it "recovers gracefully" do
      Rack::MiniProfiler.config.pre_authorize_cb = lambda { |env| true }
      allow_any_instance_of(Rack::MiniProfiler::MemoryStore).to receive(:save) {
        raise "This error"
      }
      expect(Rack::MiniProfiler.config.storage_failure).to receive(:call)
      get "/html"
    end
  end

  describe "when profiler is disabled by default" do
    before(:each) do
      Rack::MiniProfiler.config.enabled = false
      get "/html"
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
    end

    it "cannot be re-enabled via pp=enable" do
      get "/html?pp=enable"
      expect(Rack::MiniProfiler.config.enabled).to be(false)
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
      get "/html"
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
    end
  end

  context "snapshots sampling" do
    before(:each) do
      Rack::MiniProfiler.config.tap do |c|
        c.authorization_mode = :allow_authorized
        c.snapshot_every_n_requests = 1
      end
    end

    after(:each) { Rack::MiniProfiler.reset_config }

    it "does not take snapshots of paths in skip_paths" do
      config = Rack::MiniProfiler.config
      config.skip_paths = ["/path2/a"]
      get "/path2/a"
      expect(Rack::MiniProfiler.config.storage_instance.snapshots_overview).to eq([])
    end

    it "takes snapshots of requests that fail the pre_authorize_cb check" do
      Rack::MiniProfiler.config.pre_authorize_cb = lambda { |env| false }
      get "/path2/a"
      data = Rack::MiniProfiler.config.storage_instance.snapshots_overview
      expect(data.size).to eq(1)
      expect(last_response.body.include?("/mini-profiler-resources/includes.js")).to be(false)
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
      expect(data[0][:name]).to eq("GET /path2/a")
    end

    it "takes snapshots of requests that do not have valid token in cookie" do
      Rack::MiniProfiler.config.pre_authorize_cb = lambda { |env| true }
      get "/path2/a"
      data = Rack::MiniProfiler.config.storage_instance.snapshots_overview
      expect(last_response.body.include?("/mini-profiler-resources/includes.js")).to be(false)
      expect(last_response.headers.has_key?("X-MiniProfiler-Ids")).to be(false)
      expect(data.size).to eq(1)
    end

    it "does not take snapshots of requests that have valid token in cookie" do
      Rack::MiniProfiler.config.pre_authorize_cb = lambda { |env| true }
      get "/explicitly-allowed-html"
      cookies = last_response.set_cookie_header
      get "/path2/a", nil, { cookie: cookies } # no snapshot here
      data = Rack::MiniProfiler.config.storage_instance.snapshots_overview
      expect(data.size).to eq(1)
      expect(data[0][:name]).to eq("GET /explicitly-allowed-html")
    end

    it "scrubs invalid UTF-8 from raw request paths before grouping snapshots" do
      get "/path2/a", nil, "PATH_INFO" => "/path2/a/bad\xFF".b, "QUERY_STRING" => "q=\xFF".b
      expect(last_response.status).to eq(200)
      store = Rack::MiniProfiler.config.storage_instance
      group = store.snapshots_overview.first[:name]
      expect(group).to eq("GET /path2/a/bad�")
      page = store.fetch_snapshots_group(group).first
      expect { page.to_browser_json }.not_to raise_error

      Rack::MiniProfiler.config.authorization_mode = :allow_all
      get "#{Rack::MiniProfiler.config.base_url_path}snapshots"
      expect(last_response.status).to eq(200)
    end

    it "respects snapshot_every_n_requests config" do
      Rack::MiniProfiler.config.snapshot_every_n_requests = 2
      get "/path2/a"
      get "/path2/a"
      get "/path2/a"
      get "/path2/a"
      store = Rack::MiniProfiler.config.storage_instance
      groups = store.snapshots_overview
      expect(groups.size).to eq(1)
      group_name = "GET /path2/a"
      expect(groups[0][:name]).to eq(group_name)
      expect(store.snapshots_group(group_name).size).to eq(2)
    end

    it "does not take snapshots for non-2xx requests" do
      Rack::MiniProfiler.config.snapshot_every_n_requests = 1
      get "/path/that/doesnot/exist" # 404
      get "/post" # 302
      get "/notallowed" # 403
      get "/whoopsie-daisy" # 500
      post "/create" # 201
      groups = Rack::MiniProfiler.config.storage_instance.snapshots_overview
      expect(groups.size).to eq(1)
      expect(groups[0][:name]).to eq("POST /create")
    end

    it "custom fields are reset between requests" do
      get "/test-snapshots-custom-fields?field1=value1&field2=value2"
      store = Rack::MiniProfiler.config.storage_instance

      group_name = "GET /test-snapshots-custom-fields"

      id1 = store.snapshots_group(group_name).first[:id]
      snapshot1 = store.load_snapshot(id1, group_name)

      get "/test-snapshots-custom-fields?field3=value3&field4=value4"
      id2 = store.snapshots_group(group_name).find { |s| s[:id] != id1 }[:id]
      snapshot2 = store.load_snapshot(id2, group_name)

      expect(snapshot1[:custom_fields]).to eq({ "field1" => "value1", "field2" => "value2" })
      expect(snapshot2[:custom_fields]).to eq({ "field3" => "value3", "field4" => "value4" })
    end
  end

  context "without snapshot storage" do
    before do
      @tmp_path = Dir.mktmpdir
      Rack::MiniProfiler.config.storage = Rack::MiniProfiler::FileStore
      Rack::MiniProfiler.config.storage_options = { path: @tmp_path }
    end

    after { FileUtils.remove_entry(@tmp_path) }

    it "disables the snapshots link without affecting normal results" do
      get "/html"
      expect(last_response.body).to include('data-snapshots-supported="false"')
      id = last_response.headers["X-MiniProfiler-Ids"].split(",").first
      get "/mini-profiler-resources/results", id: id
      expect(last_response).to be_ok
      expect(last_response.body).to include('data-snapshots-supported="false"')
    end

    it "explains unsupported snapshot listings and grouped result requests" do
      %w[
        snapshots
        snapshots?group_name=books
        results?id=a&group=books
        results?id=a&group=books&format=md
      ].each do |path|
        get "/mini-profiler-resources/#{path}"
        expect(last_response.status).to eq(404)
        expect(last_response.body).to include("MemoryStore", "RedisStore")
      end
    end

    it "warns when sampling is configured and passes through eligible requests" do
      Rack::MiniProfiler.config.snapshot_every_n_requests = 1
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized
      expect { get "/html" }.to output(/FileStore.*snapshot/i).to_stderr
      expect(last_response).to be_ok
      expect(last_response.body).not_to include("mini-profiler-resources")
    end
  end

  context "snapshots page" do
    it "enables the snapshots link for stores that support it" do
      get "/html"
      expect(last_response.body).to include('data-snapshots-supported="true"')
    end

    it "allows only authorized users to access it" do
      base_url = Rack::MiniProfiler.config.base_url_path
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized
      get "#{base_url}snapshots"
      expect(last_response.status).to eq(404)
      expect(last_response.body).to eq("Not Found: /mini-profiler-resources/snapshots")

      get "/explicitly-allowed-html"
      cookies = last_response.set_cookie_header
      get "#{base_url}snapshots", nil, { cookie: cookies }
      expect(last_response.status).to eq(200)
      expect(last_response.body).to include('id="snapshots-data"')
    end

    it "explains the sampling configuration without exposing transport credentials" do
      config = Rack::MiniProfiler.config
      config.snapshot_every_n_requests = 1
      get "/html"
      get "#{config.base_url_path}snapshots"
      expect(last_response.body).to include(
        '"list":[]',
        '"snapshot_every_n_requests":1',
        '"transporting":false',
      )

      config.snapshots_transport_destination_url = "https://example.org/collect"
      config.snapshots_transport_auth_key = "private-key"
      get "#{config.base_url_path}snapshots"
      expect(last_response.body).to include('"transporting":true')
      expect(last_response.body).not_to include("private-key")
    end

    it "builds mount-aware links for nested base_url_path and SCRIPT_NAME" do
      config = Rack::MiniProfiler.config
      config.base_url_path = "/tools/mp/"
      get "/tools/mp/snapshots", nil, { "SCRIPT_NAME" => "/mounted" }
      store = config.storage_instance
      struct =
        Rack::MiniProfiler::TimerStruct::Page.new(
          "PATH_INFO" => "/books",
          "REQUEST_METHOD" => "GET",
        )
      store.push_snapshot(struct, "GET /books", config)

      get "/tools/mp/snapshots", nil, { "SCRIPT_NAME" => "/mounted" }
      expect(last_response).to be_ok
      overview = JSON.parse(last_response.body[%r{id="snapshots-data">(.*?)</div>}m, 1])
      group_url = overview["list"].first["url"]
      expect(group_url).to start_with("/mounted/tools/mp/snapshots?group_name=")

      get group_url.delete_prefix("/mounted"), nil, { "SCRIPT_NAME" => "/mounted" }
      expect(last_response).to be_ok
      group = JSON.parse(last_response.body[%r{id="snapshots-data">(.*?)</div>}m, 1])
      result_url = group["list"].first["url"]
      expect(result_url).to start_with("/mounted/tools/mp/results?")

      get result_url.delete_prefix("/mounted"), nil, { "SCRIPT_NAME" => "/mounted" }
      expect(last_response).to be_ok
      expect(last_response.body).to include('id="profiler-data"')
    end

    it "without group_name param it sends groups list in response" do
      base_url = Rack::MiniProfiler.config.base_url_path
      # initial request to initialize storage_instance
      get "#{base_url}snapshots"

      store = Rack::MiniProfiler.config.storage_instance
      struct =
        Rack::MiniProfiler::TimerStruct::Page.new(
          { "PATH_INFO" => "/some/path/here", "REQUEST_METHOD" => "POST" },
        )
      struct[:root].record_time(1342.314242)
      group_name = "POST /some/path/here"
      store.push_snapshot(struct, group_name, Rack::MiniProfiler.config)
      get "#{base_url}snapshots"
      expect(last_response.body).to include('id="snapshots-data"')
      expect(last_response.body).to include("/some/path/here")
      expect(last_response.body).to include(group_name)
      expect(last_response.body).to include("1342.314242")
    end

    it "with group_name params it sends a list of snapshots of the given group" do
      base_url = Rack::MiniProfiler.config.base_url_path
      # initial request to initialize storage_instance
      get "#{base_url}snapshots"

      store = Rack::MiniProfiler.config.storage_instance
      struct1 =
        Rack::MiniProfiler::TimerStruct::Page.new(
          { "PATH_INFO" => "/some/path/here", "REQUEST_METHOD" => "POST" },
        )
      struct1[:root].record_time(1342.314242)

      struct2 =
        Rack::MiniProfiler::TimerStruct::Page.new(
          { "PATH_INFO" => "/another/path/here", "REQUEST_METHOD" => "DELETE" },
        )
      struct2[:root].record_time(8342.08342)

      struct3 =
        Rack::MiniProfiler::TimerStruct::Page.new(
          { "PATH_INFO" => "/another/path/here", "REQUEST_METHOD" => "DELETE" },
        )
      struct3[:root].record_time(3084.803185)

      store.push_snapshot(struct1, "POST /some/path/here", Rack::MiniProfiler.config)
      store.push_snapshot(struct2, "DELETE /another/path/here", Rack::MiniProfiler.config)
      store.push_snapshot(struct3, "DELETE /another/path/here", Rack::MiniProfiler.config)

      qs = Rack::Utils.build_query({ group_name: "DELETE /another/path/here" })
      get "#{base_url}snapshots?#{qs}"
      expect(last_response.body).to include("<title>Rack::MiniProfiler Snapshots</title>")
      expect(last_response.body).to include('id="snapshots-data"')
      expect(last_response.body).to include(struct2[:id])
      expect(last_response.body).to include(struct3[:id])
      expect(last_response.body).to include("DELETE /another/path/here")
      expect(last_response.body).to include("3084.803185")
      expect(last_response.body).to include("8342.08342")
      expect(last_response.body).not_to include(struct1[:id])
      expect(last_response.body).not_to include("1342.314242")
    end

    it "escapes markup in the group_name param" do
      base_url = Rack::MiniProfiler.config.base_url_path
      qs = Rack::Utils.build_query({ group_name: "</div><img src=x onerror=alert(1)>" })
      get "#{base_url}snapshots?#{qs}"
      expect(last_response.status).to eq(200)
      expect(last_response.body).not_to include("</div><img")
      expect(last_response.body).to include(
        '\u003c/div\u003e\u003cimg src=x onerror=alert(1)\u003e',
      )
    end

    it "escapes markup in a snapshot results page" do
      base_url = Rack::MiniProfiler.config.base_url_path
      get "#{base_url}snapshots"

      store = Rack::MiniProfiler.config.storage_instance
      struct =
        Rack::MiniProfiler::TimerStruct::Page.new(
          {
            "PATH_INFO" => "/</script><img src=x>",
            "REQUEST_METHOD" => "GET",
            "SERVER_NAME" => "</script><img src=x onerror=alert(1)>",
          },
        )
      group_name = "GET /some/path"
      store.push_snapshot(struct, group_name, Rack::MiniProfiler.config)

      get "#{base_url}results?#{Rack::Utils.build_query({ id: struct[:id], group: group_name })}"
      expect(last_response.status).to eq(200)
      expect(last_response.body).not_to include("</script><img")
      expect(last_response.body).to include("<title>/&lt;/script&gt;&lt;img src=x&gt;")
    end

    it "escapes markup in the flamegraph page" do
      get "/html"
      store = Rack::MiniProfiler.config.storage_instance
      struct =
        Rack::MiniProfiler::TimerStruct::Page.new(
          { "PATH_INFO" => "/x", "REQUEST_METHOD" => "GET" },
        )
      struct[:flamegraph] = { frames: { 1 => { name: "</script><img src=x>" } } }
      store.save(struct)

      get "/mini-profiler-resources/flamegraph?id=#{struct[:id]}"
      expect(last_response.status).to eq(200)
      expect(last_response.body).not_to include("</script><img")
      expect(last_response.body).to include('\u003c/script\u003e\u003cimg src=x\u003e')
    end

    it "individual snapshot can be viewed" do
      base_url = Rack::MiniProfiler.config.base_url_path
      # initial request to initialize storage_instance
      get "#{base_url}snapshots"

      store = Rack::MiniProfiler.config.storage_instance
      struct =
        Rack::MiniProfiler::TimerStruct::Page.new(
          { "PATH_INFO" => "/some/path/here", "REQUEST_METHOD" => "POST" },
        )
      struct[:root].record_time(1342.314242)
      group_name = "POST /some/path/here"
      store.push_snapshot(struct, group_name, Rack::MiniProfiler.config)

      get "#{base_url}results?id=#{struct[:id]}&group=#{group_name}"
      expect(last_response.status).to eq(200)
      expect(last_response.body).to include(struct[:id])
      expect(last_response.body).to include("1342.314242")
    end

    it "when snapshot is not found a 404 response is given" do
      base_url = Rack::MiniProfiler.config.base_url_path
      get "#{base_url}results?id=nonsenseidhere&group=groupdoesnotexist"
      expect(last_response.status).to eq(404)
      expect(last_response.body).to eq("Snapshot with id 'nonsenseidhere' not found")

      get "#{base_url}results?id=%22%3E%3Cqss%3E&group=groupdoesnotexist"
      expect(last_response.status).to eq(404)
      expect(last_response.body).to eq("Snapshot with id '&quot;&gt;&lt;qss&gt;' not found"),
      "id should be escaped to prevent XSS"
    end
  end

  describe "when triggering via HTTP header" do
    it "can trigger the help option via an HTTP header" do
      get "/html", nil, { "HTTP_X_RACK_MINI_PROFILER" => "help" }
      expect(last_response.body).to include("This is the help menu")
    end
  end

  describe "with a nested request on the same thread" do
    it "keeps the outer request profiled" do
      inner =
        Rack::MiniProfiler.new(
          lambda { |env| [200, { Rack::CONTENT_TYPE => "text/html" }, +"<h1>inner</h1>"] },
        )
      outer =
        Rack::MiniProfiler.new(
          lambda do |env|
            Rack::MockRequest.new(inner).get("/inner")
            [
              200,
              { Rack::CONTENT_TYPE => "text/html" },
              +"<html><body><h1>outer</h1></body></html>",
            ]
          end,
        )

      response = Rack::MockRequest.new(outer).get("/outer")
      expect(response.status).to eq(200)
      expect(response.body).to include("mini-profiler")
    end
  end
end
