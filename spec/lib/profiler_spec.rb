# frozen_string_literal: true

require "rack"

describe Rack::MiniProfiler do
  describe "unique id" do
    before { @unique = Rack::MiniProfiler.generate_id }

    it "is not nil" do
      expect(@unique).not_to be_nil
    end

    it "is not empty" do
      expect(@unique).not_to be_empty
    end

    describe "configuration" do
      it "allows us to set configuration settings" do
        Rack::MiniProfiler.config.auto_inject = false
        expect(Rack::MiniProfiler.config.auto_inject).to eq(false)
      end

      it "allows us to start the profiler disabled" do
        Rack::MiniProfiler.config.enabled = false
        expect(Rack::MiniProfiler.config.enabled).to eq(false)
      end

      it "can reset the settings" do
        Rack::MiniProfiler.config.auto_inject = false
        Rack::MiniProfiler.reset_config
        expect(Rack::MiniProfiler.config.auto_inject).to be(true)
      end

      describe "base_url_path" do
        it "adds a trailing slash onto the base_url_path" do
          profiler = Rack::MiniProfiler.new(nil, base_url_path: "/test-resource")
          expect(profiler.config.base_url_path).to eq("/test-resource/")
        end

        it "doesn't add the trailing slash when it's already there" do
          profiler = Rack::MiniProfiler.new(nil, base_url_path: "/test-resource/")
          expect(profiler.config.base_url_path).to eq("/test-resource/")
        end
      end
    end
  end

  describe "profile method" do
    class TestClass
      def foo(bar, baz)
        [bar, baz, yield]
      end

      def kwargs_test(a, b, c = 1, d: 4)
        { a: a, b: b, c: c, d: d }
      end

      def self.bar(baz, boo)
        [baz, boo, yield]
      end
    end

    before { Rack::MiniProfiler.create_current }

    it "does not destroy a method" do
      Rack::MiniProfiler.profile_method TestClass, :foo
      expect(TestClass.new.foo("a", "b") { "c" }).to eq(%w[a b c])
      Rack::MiniProfiler.unprofile_method TestClass, :foo
    end

    it "does not destroy a singleton method" do
      Rack::MiniProfiler.profile_singleton_method TestClass, :bar
      expect(TestClass.bar("a", "b") { "c" }).to eq(%w[a b c])
      Rack::MiniProfiler.unprofile_singleton_method TestClass, :bar
    end

    it "labels a profiled method with its class name and method name" do
      Rack::MiniProfiler.profile_method TestClass, :foo
      TestClass.new.foo("a", "b") { "c" }
      expect(Rack::MiniProfiler.current.current_timer[:children].last.name).to eq("TestClass foo")
    ensure
      Rack::MiniProfiler.unprofile_method TestClass, :foo
    end

    it "labels a profiled singleton method as Class.method" do
      Rack::MiniProfiler.profile_singleton_method TestClass, :bar
      TestClass.bar("a", "b") { "c" }
      expect(Rack::MiniProfiler.current.current_timer[:children].last.name).to eq("TestClass.bar")
    ensure
      Rack::MiniProfiler.unprofile_singleton_method TestClass, :bar
    end

    it "keeps the default label of a singleton method on an anonymous module" do
      anonymous =
        Module.new do
          def self.baz
            :baz
          end
        end
      Rack::MiniProfiler.profile_singleton_method anonymous, :baz
      anonymous.baz
      expect(Rack::MiniProfiler.current.current_timer[:children].last.name).to eq(
        "#{anonymous.singleton_class} baz",
      )
    end

    it "labels a singleton method with the real name of a class that defines its own name method" do
      klass =
        Class.new do
          def self.name(value)
            value
          end

          def self.qux
            :qux
          end
        end
      stub_const("NamedByDsl", klass)
      Rack::MiniProfiler.profile_singleton_method klass, :qux
      klass.qux
      expect(Rack::MiniProfiler.current.current_timer[:children].last.name).to eq("NamedByDsl.qux")
    end

    it "keeps the default label of a singleton method on a plain object" do
      object = Object.new
      def object.quux
        :quux
      end
      Rack::MiniProfiler.profile_singleton_method object, :quux
      object.quux
      expect(Rack::MiniProfiler.current.current_timer[:children].last.name).to eq(
        "#{object.singleton_class} quux",
      )
    end

    it "optional positional args and keyword args should not conflict" do
      block_args = nil
      Rack::MiniProfiler.profile_method(TestClass, :kwargs_test) do |a, b, c = 1, d: 4|
        block_args = { a: a, b: b, c: c, d: d }
      end
      expect(TestClass.new.kwargs_test(10, 20, d: 90)).to eq({ a: 10, b: 20, c: 1, d: 90 })
      expect(block_args).to eq({ a: 10, b: 20, c: 1, d: 90 })
    end
  end

  describe "step" do
    describe "basic usage" do
      it "yields the block given" do
        Rack::MiniProfiler.create_current
        expect(Rack::MiniProfiler.step("test") { "mini profiler" }).to eq("mini profiler")
      end
    end

    describe "typical usage" do
      before do
        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        clock_set(start)
        Rack::MiniProfiler.create_current
        clock_set(start + 1)

        Rack::MiniProfiler.step("outer") do
          clock_set(start + 1 + 2)
          Rack::MiniProfiler.step("inner") { clock_set(start + 1 + 2 + 3) }
          clock_set(start + 1 + 2 + 3 + 4)
        end

        @page_struct = Rack::MiniProfiler.current.page_struct
        @root = @page_struct.root
        @root.record_time

        @outer = @page_struct.root.children[0]
        @inner = @outer.children[0]
      end

      after { clock_back_to_normal }

      it "measures total duration correctly" do
        expect(@page_struct.duration_ms).to be_within(0.1).of(10 * 1000)
      end

      it "measures outer start time correctly" do
        expect(@outer.start_ms).to be_within(0.1).of(1 * 1000)
      end

      it "measures outer duration correctly" do
        expect(@outer.duration_ms).to be_within(0.1).of(9 * 1000)
      end

      it "measures inner start time correctly" do
        expect(@inner.start_ms).to be_within(0.1).of(3 * 1000)
      end

      it "measures inner duration correctly" do
        expect(@inner.duration_ms).to be_within(0.1).of(3 * 1000)
      end
    end
  end

  describe "#ids" do
    let(:profiler) do
      Rack::MiniProfiler.new(
        nil,
        base_url_path: "/test-resource",
        storage: Rack::MiniProfiler::MemoryStore,
        user_provider: Proc.new { |env| user_id },
      )
    end

    let(:current) { Rack::MiniProfiler.create_current }
    let(:current_id) { current.page_struct[:id] }
    let(:user_id) { "user1" }
    let(:storage) { profiler.instance_variable_get(:@storage) } # not perfect but ...

    before { current }

    it "returns current id" do
      expect(profiler.ids(user_id)).to eq([current_id])
    end

    it "uses existing ids" do
      storage.set_unviewed(user_id, 1)
      storage.set_unviewed(user_id, 2)

      expect(profiler.ids(user_id)).to eq([current_id, 1, 2])
    end

    it "caps at config.max_traces_to_show ids" do
      25.times { |i| storage.set_unviewed(user_id, i + 1) }

      expect(profiler.ids(user_id)).to eq(
        [current_id, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19],
      )
    end
  end

  describe ".binds_to_params" do
    before { Rack::MiniProfiler.config.max_sql_param_length = nil }

    it "redacts common sensitive bind names case-insensitively by default" do
      sensitive = %w[
        password
        PASSWORD
        passwd
        encrypted_password
        api_key
        API_KEY
        access_token
        secret
        client_secret
        salt
        otp_code
        email
        ssn
        cvv
        cvc
        certificate_pem
      ]
      safe = %w[id name author_id created_at]
      binds = (sensitive + safe).map { |name| [name, "value"] }
      params = Rack::MiniProfiler.binds_to_params(binds).to_h
      sensitive.each { |name| expect(params[name]).to be_nil, "expected #{name} to be redacted" }
      safe.each { |name| expect(params[name]).to eq("value") }
    end

    it "cannot redact positional binds by name" do
      expect(Rack::MiniProfiler.binds_to_params(["hunter2"])).to eq([%w[param hunter2]])
    end
  end

  describe ".snapshots_transporter?" do
    it "returns true only if both destination URL and auth key are set" do
      expect(Rack::MiniProfiler.snapshots_transporter?).to eq(false)

      Rack::MiniProfiler.config.snapshots_transport_destination_url = "http://example.com"
      expect(Rack::MiniProfiler.snapshots_transporter?).to eq(false)

      Rack::MiniProfiler.config.snapshots_transport_auth_key = "somekeyhere"
      Rack::MiniProfiler.config.snapshots_transport_destination_url = nil
      expect(Rack::MiniProfiler.snapshots_transporter?).to eq(false)

      Rack::MiniProfiler.config.snapshots_transport_destination_url = "http://example.com"
      expect(Rack::MiniProfiler.snapshots_transporter?).to eq(true)
    end
  end

  describe "#call" do
    let(:app) { lambda { |env| [200, {}, ["OK"]] } }
    let(:profiler) { Rack::MiniProfiler.new(app) }

    it "returns error response when stackprof isn't installed" do
      response = profiler.call({ "PATH_INFO" => "/", "QUERY_STRING" => "pp=flamegraph" })

      expect(response).to match(
        [
          200,
          {
            Rack::CONTENT_TYPE => "text/plain; charset=utf-8",
            Rack::CACHE_CONTROL => "no-store",
            "x-content-type-options" => "nosniff",
            "referrer-policy" => "no-referrer",
            "x-frame-options" => "SAMEORIGIN",
            "x-miniprofiler-report" => "1",
            Rack::SET_COOKIE => %r{^__profilin=p%3Dt; path=/; httponly; samesite=lax$}i,
          },
          ["Please install the stackprof gem and require it: add gem 'stackprof' to your Gemfile"],
        ],
      )
    end

    it "leaves a discarded app response untouched when a flamegraph referer has no StackProf" do
      hide_const("StackProf")
      app_response = [200, {}, ["app response"]]
      expect(app).to receive(:call).once do
        described_class.discard_results
        app_response
      end
      env = Rack::MockRequest.env_for("/", "HTTP_REFERER" => "/other?pp=async-flamegraph")
      env["QUERY_STRING"] = "unrelated=%XX"

      status, headers, body = profiler.call(env)
      expect(status).to eq(200)
      expect(headers["x-miniprofiler-report"]).to be_nil
      expect(body).to equal(app_response[2])
    end

    it "returns error response when memory_profiler isn't installed" do
      original_enable_advanced_debugging_tools =
        Rack::MiniProfiler.config.enable_advanced_debugging_tools
      Rack::MiniProfiler.config.enable_advanced_debugging_tools = true

      response = profiler.call({ "PATH_INFO" => "/", "QUERY_STRING" => "pp=profile-memory" })

      expect(response).to match(
        [
          500,
          {
            Rack::CONTENT_TYPE => "text/plain; charset=utf-8",
            Rack::CACHE_CONTROL => "no-store",
            "x-content-type-options" => "nosniff",
            "referrer-policy" => "no-referrer",
            "x-frame-options" => "SAMEORIGIN",
            "x-miniprofiler-report" => "1",
            Rack::SET_COOKIE => %r{^__profilin=p%3Dt; path=/; httponly; samesite=lax$}i,
          },
          [
            "Please install the memory_profiler gem and require it: add gem 'memory_profiler' to your Gemfile",
          ],
        ],
      )
    ensure
      Rack::MiniProfiler.config.enable_advanced_debugging_tools =
        original_enable_advanced_debugging_tools
    end

    it "returns a 503 without calling the app when the GC capture lock is held" do
      allow(described_class.config).to receive(:enable_advanced_debugging_tools).and_return(true)
      expect(app).not_to receive(:call)

      described_class::MemoryReport::LOCK.synchronize do
        status, headers, body = profiler.call(Rack::MockRequest.env_for("/?pp=profile-gc"))
        expect(status).to eq(503)
        expect(headers[Rack::CACHE_CONTROL]).to eq("no-store")
        expect(body.join).to include("profiling is already in progress")
      end
    end

    it "returns a 422 without exposing a partial sync memory report or replaying the app" do
      allow(described_class.config).to receive(:enable_advanced_debugging_tools).and_return(true)
      stub_const("#{described_class}::MemoryReport::SYNC_MAX_BYTES", 20)
      stub_const(
        "MemoryProfiler",
        Module.new do
          def self.report(_options)
            yield
            self
          end

          def self.pretty_print(io)
            io.puts "private memory data"
            io.puts "too much"
          end
        end,
      )
      body = double("application body")
      expect(app).to receive(:call).once.and_return([200, {}, body])
      expect(body).to receive(:close).once

      status, headers, result = profiler.call(Rack::MockRequest.env_for("/?pp=profile-memory"))
      expect(status).to eq(422)
      expect(headers["x-miniprofiler-report"]).to eq("1")
      expect(result).to eq(
        [
          "Memory report exceeds the output size limit. Lower memory_profiler_top or use " \
            "memory_profiler_allow_files or memory_profiler_ignore_files to narrow the report.",
        ],
      )
    end

    it "passes valid flamegraph options to StackProf.run" do
      stackprof = double
      stub_const("StackProf", stackprof)
      allow(stackprof).to receive(:respond_to?).with(:run).and_return(true)
      expect(stackprof).to receive(:run).with(
        hash_including(mode: :cpu, ignore_gc: true, interval: 5000),
      ).and_return({})
      profiler.call(
        Rack::MockRequest.env_for(
          "/?pp=flamegraph&flamegraph_sample_rate=5&flamegraph_mode=cpu&flamegraph_ignore_gc=true",
        ),
      )

      expect(stackprof).to receive(:run).with(hash_including(interval: 51_000)).and_return({})
      profiler.call(Rack::MockRequest.env_for("/?pp=flamegraph&flamegraph_sample_rate=51"))

      expect(stackprof).to receive(:run).with(hash_including(interval: 250)).and_return({})
      profiler.call(Rack::MockRequest.env_for("/?pp=flamegraph_embed&flamegraph_sample_rate=0.25"))
    end

    it "falls back to the configured flamegraph_sample_rate for out-of-range or non-numeric values" do
      stackprof = double
      stub_const("StackProf", stackprof)
      allow(stackprof).to receive(:respond_to?).with(:run).and_return(true)

      %w[0 -1 abc 0.0001 1000 1e300 NaN Infinity].each do |rate|
        expect(stackprof).to receive(:run).with(hash_including(interval: 500)).and_return({})
        profiler.call(Rack::MockRequest.env_for("/?pp=flamegraph&flamegraph_sample_rate=#{rate}"))
      end
    end

    it "matches HTTP_REFERER async-flamegraph on exact query boundaries and handles invalid UTF-8" do
      stackprof = double
      stub_const("StackProf", stackprof)
      allow(stackprof).to receive(:respond_to?).with(:run).and_return(true)

      expect(stackprof).to receive(:run).once.and_yield.and_return({})
      profiler.call(
        Rack::MockRequest.env_for(
          "/",
          "HTTP_REFERER" => "/origin?a=1&pp=async-flamegraph&b=2#section",
        ),
      )

      expect(stackprof).not_to receive(:run)
      [
        "/search?q=pp=async-flamegraph",
        "/pp=async-flamegraph",
        "/origin?otherpp=async-flamegraph",
        "/origin?bad=\xFF".dup,
      ].each do |referer|
        status, = profiler.call(Rack::MockRequest.env_for("/", "HTTP_REFERER" => referer))
        expect(status).to eq(200)
      end
    end

    it "returns a 400 when Rack query parsing raises RangeError for flamegraph options" do
      stackprof = double("stackprof")
      stub_const("StackProf", stackprof)
      allow(stackprof).to receive(:respond_to?).with(:run).and_return(true)
      expect(stackprof).not_to receive(:run)
      allow(Rack::Utils).to receive(:parse_nested_query).and_raise(
        RangeError,
        "query limit exceeded",
      )

      status, headers, body = profiler.call(Rack::MockRequest.env_for("/?pp=flamegraph"))
      expect(status).to eq(400)
      expect(headers["x-content-type-options"]).to eq("nosniff")
      expect(body).to eq(["Invalid flamegraph options."])
    end

    it "returns a 400 for malformed flamegraph shapes and Rack query parsing errors" do
      stackprof = double("stackprof")
      stub_const("StackProf", stackprof)
      expect(stackprof).not_to receive(:run)
      expect(app).not_to receive(:call)

      [
        "pp=flamegraph&flamegraph_sample_rate[]=1",
        "pp=flamegraph&flamegraph_mode[key]=cpu",
        "pp=async-flamegraph&flamegraph_ignore_gc[]=true",
        "pp=flamegraph&flamegraph_mode=%FF",
        "pp=flamegraph&flamegraph_mode=%XX",
        "pp=flamegraph&flamegraph_mode[key]=cpu&flamegraph_mode[]=wall",
        "pp=flamegraph&flamegraph_mode#{"[key]" * 512}=cpu",
      ].each do |query|
        env = Rack::MockRequest.env_for("/").merge("QUERY_STRING" => query)
        status, headers, body = profiler.call(env)
        expect(status).to eq(400)
        expect(headers["x-content-type-options"]).to eq("nosniff")
        expect(body).to eq(["Invalid flamegraph options."])
      end
    end

    it "propagates Rack query errors raised by the app during a flamegraph" do
      stackprof = Module.new { def self.run(**_options) = yield }
      stub_const("StackProf", stackprof)
      expect(app).to receive(:call).once.and_raise(
        Rack::QueryParser::ParameterTypeError,
        "app error",
      )

      expect { profiler.call(Rack::MockRequest.env_for("/?pp=flamegraph")) }.to raise_error(
        Rack::QueryParser::ParameterTypeError,
        "app error",
      )
    end
  end
end
