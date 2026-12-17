# frozen_string_literal: true

require "spec_helper"
require "net/http"
require "rails"
require File.expand_path("../../lib/mini_profiler_rails/railtie", __dir__)

describe Rack::MiniProfiler::ProfilingMethods do
  after do
    Rack::MiniProfiler.current = nil
    Rack::MiniProfiler.deauthorize_request
    Process.back_to_normal
  end

  describe "#counter" do
    it "returns block value without reading the monotonic clock when current is nil" do
      Rack::MiniProfiler.current = nil
      expect(Process).not_to receive(:clock_gettime)

      expect(Rack::MiniProfiler.counter("redis") { :ok }).to eq(:ok)
    end

    it "returns nil without reading the monotonic clock when current is nil and no block is given" do
      Rack::MiniProfiler.current = nil
      expect(Process).not_to receive(:clock_gettime)

      expect(Rack::MiniProfiler.counter("redis", 12.5)).to be_nil
    end

    it "records custom timing when current is present and authorized" do
      Rack::MiniProfiler.authorize_request
      context = Rack::MiniProfiler.create_current
      Process.clock_set(1.0)

      result =
        Rack::MiniProfiler.counter("Redis", commands: 10) do
          Process.clock_set(1.025)
          :pipelined
        end

      expect(result).to eq(:pipelined)
      stats = context.page_struct[:custom_timing_stats]["Redis"]
      expect(stats[:count]).to eq(10)
      expect(stats[:duration]).to be_within(0.01).of(25.0)
    end

    it "records custom timing in allow_all mode without calling authorize_request" do
      Rack::MiniProfiler.reset_config
      Rack::MiniProfiler.config.authorization_mode = :allow_all
      store = Rack::MiniProfiler::MemoryStore.new
      inner =
        lambda do |_env|
          Rack::MiniProfiler.counter("redis", 15.0)
          [200, { Rack::CONTENT_TYPE => "text/plain" }, ["ok"]]
        end
      profiler = Rack::MiniProfiler.new(inner, storage_instance: store)
      response = Rack::MockRequest.new(profiler).get("/")

      page = store.load(response["x-miniprofiler-ids"].split(",").first)
      stats = page[:custom_timing_stats]["redis"]
      expect(stats[:count]).to eq(1)
      expect(stats[:duration]).to eq(15.0)
    ensure
      Rack::MiniProfiler.reset_config
    end

    it "discards counter timings on unauthorized requests in allow_authorized mode" do
      Rack::MiniProfiler.reset_config
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized
      store = Rack::MiniProfiler::MemoryStore.new
      inner =
        lambda do |env|
          Rack::MiniProfiler.authorize_request if env["authorize"]
          Rack::MiniProfiler.counter("redis", 12.5)
          [200, { Rack::CONTENT_TYPE => "text/plain" }, ["ok"]]
        end
      profiler = Rack::MiniProfiler.new(inner, storage_instance: store)
      req = Rack::MockRequest.new(profiler)

      first = req.get("/", "authorize" => true)
      cookie = Array(first[Rack::SET_COOKIE]).first.split(";").first

      expect(store).to receive(:save).once.and_call_original
      unauth = req.get("/", "HTTP_COOKIE" => cookie)
      expect(unauth["x-miniprofiler-ids"]).to be_nil

      auth = req.get("/", "HTTP_COOKIE" => cookie, "authorize" => true)
      page = store.load(auth["x-miniprofiler-ids"].split(",").first)
      expect(page[:custom_timing_stats]["redis"][:count]).to eq(1)
      expect(page[:custom_timing_stats]["redis"][:duration]).to eq(12.5)
    ensure
      Rack::MiniProfiler.reset_config
    end

    it "returns block value safely when the block clears current" do
      Rack::MiniProfiler.authorize_request
      Rack::MiniProfiler.create_current

      result =
        Rack::MiniProfiler.counter("redis") do
          Rack::MiniProfiler.current = nil
          :cleared
        end

      expect(result).to eq(:cleared)
    end
  end

  describe "#profile_method and #unprofile_method" do
    let(:klass) do
      Class.new do
        def foo(x)
          "foo:#{x}"
        end

        def foo?(x)
          "foo?:#{x}"
        end

        def foo!(x)
          "foo!:#{x}"
        end

        def foo_query(x)
          "foo_query:#{x}"
        end

        def foo_bang(x)
          "foo_bang:#{x}"
        end

        def foo=(x)
          @foo_val = x
        end

        def foo_name(x)
          "foo_name:#{x}"
        end

        def +(other)
          "plus:#{other}"
        end

        def __mp_tmp_profiled_method
          :app_temp_method
        end
      end
    end

    it "profiles :foo then :foo_name without helper collisions and isolates unprofile" do
      Rack::MiniProfiler.profile_method(klass, :foo) { |x| "label_foo:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo_name) { |x| "label_foo_name:#{x}" }

      context = Rack::MiniProfiler.create_current
      obj = klass.new

      expect(obj.foo(1)).to eq("foo:1")
      expect(obj.foo_name(2)).to eq("foo_name:2")
      expect(context.current_timer.children.map(&:name)).to eq(%w[label_foo:1 label_foo_name:2])

      Rack::MiniProfiler.unprofile_method(klass, :foo)
      expect(obj.foo(3)).to eq("foo:3")
      expect(obj.foo_name(4)).to eq("foo_name:4")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo:1 label_foo_name:2 label_foo_name:4],
      )

      Rack::MiniProfiler.unprofile_method(klass, :foo_name)
      expect(obj.foo_name(5)).to eq("foo_name:5")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo:1 label_foo_name:2 label_foo_name:4],
      )
      leftover =
        (klass.instance_methods(false) + klass.private_instance_methods(false)).select do |m|
          m.to_s.include?("mini_profiler")
        end
      expect(leftover).to be_empty
    end

    it "profiles :foo_name then :foo without helper collisions and isolates unprofile" do
      Rack::MiniProfiler.profile_method(klass, :foo_name) { |x| "label_foo_name:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo) { |x| "label_foo:#{x}" }

      context = Rack::MiniProfiler.create_current
      obj = klass.new

      expect(obj.foo_name(1)).to eq("foo_name:1")
      expect(obj.foo(2)).to eq("foo:2")
      expect(context.current_timer.children.map(&:name)).to eq(%w[label_foo_name:1 label_foo:2])

      Rack::MiniProfiler.unprofile_method(klass, :foo_name)
      expect(obj.foo_name(3)).to eq("foo_name:3")
      expect(obj.foo(4)).to eq("foo:4")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo_name:1 label_foo:2 label_foo:4],
      )

      Rack::MiniProfiler.unprofile_method(klass, :foo)
      expect(obj.foo(5)).to eq("foo:5")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo_name:1 label_foo:2 label_foo:4],
      )
      leftover =
        (klass.instance_methods(false) + klass.private_instance_methods(false)).select do |m|
          m.to_s.include?("mini_profiler")
        end
      expect(leftover).to be_empty
    end

    it "does not overwrite or remove an app method named __mp_tmp_profiled_method when profiling operators" do
      Rack::MiniProfiler.profile_method(klass, :+) { |rhs| "op_plus:#{rhs}" }

      context = Rack::MiniProfiler.create_current
      obj = klass.new

      expect(obj.__mp_tmp_profiled_method).to eq(:app_temp_method)
      expect(obj + "x").to eq("plus:x")
      expect(context.current_timer.children.map(&:name)).to eq(["op_plus:x"])

      Rack::MiniProfiler.unprofile_method(klass, :+)
      expect(obj.__mp_tmp_profiled_method).to eq(:app_temp_method)
      expect(obj + "y").to eq("plus:y")
      expect(context.current_timer.children.map(&:name)).to eq(["op_plus:x"])
      leftover =
        (klass.instance_methods(false) + klass.private_instance_methods(false)).select do |m|
          m.to_s.include?("mini_profiler")
        end
      expect(leftover).to be_empty
    end

    it "profiles and unprofiles :foo, :foo?, and :foo! independently without clobbering (foo first)" do
      Rack::MiniProfiler.profile_method(klass, :foo) { |x| "label_foo:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo?) { |x| "label_foo?:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo!) { |x| "label_foo!:#{x}" }

      expect(klass.method_defined?(:foo_with_mini_profiler)).to be(true)
      expect(klass.method_defined?(:foo_without_mini_profiler)).to be(true)

      context = Rack::MiniProfiler.create_current
      obj = klass.new

      expect(obj.foo(1)).to eq("foo:1")
      expect(obj.foo?(2)).to eq("foo?:2")
      expect(obj.foo!(3)).to eq("foo!:3")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo:1 label_foo?:2 label_foo!:3],
      )

      Rack::MiniProfiler.unprofile_method(klass, :foo?)
      expect(obj.foo(4)).to eq("foo:4")
      expect(obj.foo?(5)).to eq("foo?:5")
      expect(obj.foo!(6)).to eq("foo!:6")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo:1 label_foo?:2 label_foo!:3 label_foo:4 label_foo!:6],
      )

      Rack::MiniProfiler.unprofile_method(klass, :foo!)
      expect(obj.foo(7)).to eq("foo:7")
      expect(obj.foo?(8)).to eq("foo?:8")
      expect(obj.foo!(9)).to eq("foo!:9")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo:1 label_foo?:2 label_foo!:3 label_foo:4 label_foo!:6 label_foo:7],
      )

      Rack::MiniProfiler.unprofile_method(klass, :foo)
      expect(obj.foo(10)).to eq("foo:10")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo:1 label_foo?:2 label_foo!:3 label_foo:4 label_foo!:6 label_foo:7],
      )
      leftover =
        (klass.instance_methods(false) + klass.private_instance_methods(false)).select do |m|
          m.to_s.include?("mini_profiler")
        end
      expect(leftover).to be_empty
    end

    it "profiles and unprofiles :foo?, :foo!, and :foo independently without clobbering (punctuated first)" do
      Rack::MiniProfiler.profile_method(klass, :foo?) { |x| "label_foo?:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo!) { |x| "label_foo!:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo) { |x| "label_foo:#{x}" }

      context = Rack::MiniProfiler.create_current
      obj = klass.new

      expect(obj.foo?(1)).to eq("foo?:1")
      expect(obj.foo!(2)).to eq("foo!:2")
      expect(obj.foo(3)).to eq("foo:3")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo?:1 label_foo!:2 label_foo:3],
      )

      Rack::MiniProfiler.unprofile_method(klass, :foo)
      expect(obj.foo?(4)).to eq("foo?:4")
      expect(obj.foo!(5)).to eq("foo!:5")
      expect(obj.foo(6)).to eq("foo:6")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo?:1 label_foo!:2 label_foo:3 label_foo?:4 label_foo!:5],
      )

      Rack::MiniProfiler.unprofile_method(klass, :foo!)
      expect(obj.foo?(7)).to eq("foo?:7")
      expect(obj.foo!(8)).to eq("foo!:8")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo?:1 label_foo!:2 label_foo:3 label_foo?:4 label_foo!:5 label_foo?:7],
      )

      Rack::MiniProfiler.unprofile_method(klass, :foo?)
      expect(obj.foo?(9)).to eq("foo?:9")
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo?:1 label_foo!:2 label_foo:3 label_foo?:4 label_foo!:5 label_foo?:7],
      )
      leftover =
        (klass.instance_methods(false) + klass.private_instance_methods(false)).select do |m|
          m.to_s.include?("mini_profiler")
        end
      expect(leftover).to be_empty
    end

    it "does not clobber unprofiled punctuated siblings or collide with _query/_bang/setter methods" do
      Rack::MiniProfiler.profile_method(klass, :foo) { |x| "label_foo:#{x}" }

      # Unprofiling unprofiled punctuated siblings must be a no-op
      Rack::MiniProfiler.unprofile_method(klass, :foo?)
      Rack::MiniProfiler.unprofile_method(klass, :foo!)

      context = Rack::MiniProfiler.create_current
      obj = klass.new
      expect(obj.foo(1)).to eq("foo:1")
      expect(obj.foo?(2)).to eq("foo?:2")
      expect(obj.foo!(3)).to eq("foo!:3")
      expect(context.current_timer.children.map(&:name)).to eq(["label_foo:1"])

      # Distinct from foo_query, foo_bang, and foo=
      Rack::MiniProfiler.profile_method(klass, :foo?) { |x| "label_foo?:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo_query) { |x| "label_foo_query:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo!) { |x| "label_foo!:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo_bang) { |x| "label_foo_bang:#{x}" }
      Rack::MiniProfiler.profile_method(klass, :foo=) { |x| "label_foo=:#{x}" }

      expect(obj.foo?(4)).to eq("foo?:4")
      expect(obj.foo_query(5)).to eq("foo_query:5")
      expect(obj.foo!(6)).to eq("foo!:6")
      expect(obj.foo_bang(7)).to eq("foo_bang:7")
      expect(obj.foo = 8).to eq(8)
      expect(context.current_timer.children.map(&:name)).to eq(
        %w[label_foo:1 label_foo?:4 label_foo_query:5 label_foo!:6 label_foo_bang:7 label_foo=:8],
      )

      %i[foo foo? foo_query foo! foo_bang foo=].each do |m|
        Rack::MiniProfiler.unprofile_method(klass, m)
      end
      leftover =
        (klass.instance_methods(false) + klass.private_instance_methods(false)).select do |m|
          m.to_s.include?("mini_profiler")
        end
      expect(leftover).to be_empty
    end
  end

  describe "Net::HTTP patch" do
    let(:fake_http_class) do
      Class.new do
        attr_reader :calls

        def request(req, body = nil)
          (@calls ||= []) << [req, body, block_given? ? yield(:response) : nil]
          :ok
        end
      end
    end

    [false, true].each do |use_prepend|
      context "with #{use_prepend ? "prepend" : "alias_method"} patch" do
        let(:http) { fake_http_class.new }

        before do
          stub_const("Net::HTTP", fake_http_class)
          stub_const("Rack::MINI_PROFILER_PREPEND_NET_HTTP_PATCH", true) if use_prepend
          load File.expand_path("../../lib/patches/net_patches.rb", __dir__)
        end

        after do
          if use_prepend && defined?(::NetHTTPWithMiniProfiler)
            Object.send(:remove_const, :NetHTTPWithMiniProfiler)
          end
        end

        it "bypasses step and request metadata when unprofiled" do
          Rack::MiniProfiler.current = nil
          request = double("unprofiled_request")
          expect(request).not_to receive(:method)
          expect(request).not_to receive(:path)
          expect(Rack::MiniProfiler).not_to receive(:step)

          expect(http.request(request, "payload") { |r| [:yielded, r] }).to eq(:ok)
          expect(http.calls).to eq([[request, "payload", %i[yielded response]]])
        end

        it "wraps request in a step and forwards arguments and block when profiled" do
          context = Rack::MiniProfiler.create_current
          request = double("profiled_request", method: "POST", path: "/items")

          expect(http.request(request, "body") { |r| [:yielded, r] }).to eq(:ok)
          expect(http.calls).to eq([[request, "body", %i[yielded response]]])
          expect(context.current_timer.children.map(&:name)).to eq(["Net::HTTP POST /items"])
        end
      end
    end
  end

  describe "Rack::MiniProfilerRails.subscribe" do
    it "wraps the subscriber block in a silenceable Subscriber for ActiveSupport::Notifications.monotonic_subscribe" do
      handler = proc { |name, start, finish, id, payload| [name, start, finish, id, payload] }
      captured = nil
      allow(ActiveSupport::Notifications).to receive(:monotonic_subscribe) do |event, subscriber|
        captured = [event, subscriber]
      end

      Rack::MiniProfilerRails.subscribe("test.event", &handler)

      expect(captured[0]).to eq("test.event")
      expect(captured[1]).to be_a(Rack::MiniProfilerRails::Subscriber)
      expect(captured[1]).to respond_to(:silenced?)
      expect(captured[1].silenced?("test.event")).to be(true)
      expect(captured[1].call("test.event", 1.0, 2.0, "id", { ok: true })).to eq(
        ["test.event", 1.0, 2.0, "id", { ok: true }],
      )
    end
  end
end
