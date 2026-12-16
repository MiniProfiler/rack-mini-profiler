# frozen_string_literal: true

require "spec_helper"
require "rack/mock"

describe "Middleware and patch performance wrappers" do
  after do
    Rack::MiniProfiler.current = nil
    Rack::MiniProfiler.deauthorize_request
    Rack::MiniProfiler.reset_config
  end

  describe "user(env) call deduplication" do
    it "calls user_provider only once per profiled HTML request even when trimming unviewed IDs" do
      calls = 0
      store = Rack::MiniProfiler::MemoryStore.new
      Rack::MiniProfiler.config.user_provider =
        lambda do |_env|
          calls += 1
          "user-1"
        end
      Rack::MiniProfiler.config.max_traces_to_show = 2
      store.set_unviewed("user-1", "old-1")
      store.set_unviewed("user-1", "old-2")
      store.set_unviewed("user-1", "old-3")

      app = ->(_env) { [200, { Rack::CONTENT_TYPE => "text/html" }, [+"<body>hi</body>"]] }
      profiler = Rack::MiniProfiler.new(app, storage_instance: store)

      response = Rack::MockRequest.new(profiler).get("/page")

      expect(response.status).to eq(200)
      expect(calls).to eq(1)
      expect(response.headers["x-miniprofiler-ids"].split(",").size).to eq(2)
      expect(store.get_unviewed_ids("user-1").size).to eq(2)
    end

    it "calls user_provider only once in ids(env) when trimming unviewed IDs" do
      calls = 0
      store = Rack::MiniProfiler::MemoryStore.new
      Rack::MiniProfiler.config.user_provider =
        lambda do |_env|
          calls += 1
          "user-2"
        end
      Rack::MiniProfiler.config.max_traces_to_show = 1
      store.set_unviewed("user-2", "old-1")
      store.set_unviewed("user-2", "old-2")

      profiler = Rack::MiniProfiler.new(->(_) { [200, {}, []] }, storage_instance: store)
      env = Rack::MockRequest.env_for("/page")
      Rack::MiniProfiler.create_current(env)

      ids = profiler.ids(env)
      expect(ids.size).to eq(1)
      expect(calls).to eq(1)
    end

    it "preserves a nil user from user_provider without calling it a second time" do
      calls = 0
      store = Rack::MiniProfiler::MemoryStore.new
      Rack::MiniProfiler.config.user_provider =
        lambda do |_env|
          calls += 1
          nil
        end

      app = ->(_env) { [200, { Rack::CONTENT_TYPE => "text/html" }, [+"<body>hi</body>"]] }
      profiler = Rack::MiniProfiler.new(app, storage_instance: store)

      response = Rack::MockRequest.new(profiler).get("/page")
      expect(response.status).to eq(200)
      expect(calls).to eq(1)
    end
  end

  describe "Rack::MiniProfiler.profile_method" do
    let(:target_class) do
      Class.new do
        def initialize(label = "inst")
          @label = label
          @items = {}
        end

        def compute(a, b = 2, scale: 1)
          base = (a + b) * scale
          block_given? ? yield(base) : base
        end

        def ready?(flag)
          !!flag
        end

        def bang!(val)
          val
        end

        def [](key)
          @items[key]
        end

        def []=(key, val)
          @items[key] = val
        end

        def +(other)
          @label + other
        end

        protected

        def guarded(x)
          x * 2
        end

        private

        def secret(x)
          x + 1
        end

        public

        def call_secret(x)
          secret(x)
        end

        def call_guarded(other, x)
          other.guarded(x)
        end
      end
    end

    it "forwards regular, punctuation, and operator methods cleanly on the unprofiled path" do
      Rack::MiniProfiler.profile_method(target_class, :compute) do |a, _b = 2, scale: 1|
        "c:#{a}:#{scale}"
      end
      Rack::MiniProfiler.profile_method(target_class, :ready?)
      Rack::MiniProfiler.profile_method(target_class, :bang!)
      Rack::MiniProfiler.profile_method(target_class, :[])
      Rack::MiniProfiler.profile_method(target_class, :[]=)

      obj = target_class.new
      Rack::MiniProfiler.current = nil

      expect(obj.compute(1, 2, scale: 3)).to eq(9)
      expect(obj.compute(1, 2, scale: 3) { |v| v + 1 }).to eq(10)
      expect(obj.ready?(true)).to be(true)
      expect(obj.bang!(1)).to eq(1)
      expect(obj[:k] = :v).to eq(:v)
      expect(obj[:k]).to eq(:v)
    end

    it "preserves kwargs, blocks, return semantics, and ensures timer cleanup when profiled and unprofiled" do
      Rack::MiniProfiler.profile_method(target_class, :compute) do |a, b = 2, scale: 1|
        "#{@label}:#{a}:#{b}:#{scale}"
      end

      obj = target_class.new("calc")

      # Unprofiled early return from block
      Rack::MiniProfiler.current = nil
      unprofiled_caller =
        lambda do
          obj.compute(3, 4, scale: 2) { |v| return :early_unprofiled, v }
          :unreachable
        end
      expect(unprofiled_caller.call).to eq([:early_unprofiled, 14])

      # Profiled normal call
      context = Rack::MiniProfiler.create_current
      root = context.current_timer
      expect(obj.compute(3, scale: 5) { |v| v + 1 }).to eq(26)
      expect(context.current_timer).to equal(root)
      expect(root[:children].last.name).to eq("calc:3:2:5")

      # Profiled early return from block still finishes timer and restores current_timer
      profiled_caller =
        lambda do
          obj.compute(1, 2, scale: 3) { |v| return :early_profiled, v }
          :unreachable
        end
      expect(profiled_caller.call).to eq([:early_profiled, 9])
      expect(context.current_timer).to equal(root)
      expect(root[:children].last.name).to eq("calc:1:2:3")
    end

    it "handles ?, !, setters, and operator methods when profiled and unprofiles cleanly" do
      Rack::MiniProfiler.profile_method(target_class, :ready?)
      Rack::MiniProfiler.profile_method(target_class, :bang!)
      Rack::MiniProfiler.profile_method(target_class, :[])
      Rack::MiniProfiler.profile_method(target_class, :[]=)
      Rack::MiniProfiler.profile_method(target_class, :+) { |rhs| "plus #{rhs}" }

      context = Rack::MiniProfiler.create_current
      obj = target_class.new("hi")

      expect(obj.ready?(1)).to be(true)
      expect(obj.bang!(:ok)).to eq(:ok)
      obj[:a] = 42
      expect(obj[:a]).to eq(42)
      expect(obj + "!").to eq("hi!")

      names = context.current_timer[:children].map(&:name)
      expect(names).to include("plus !")
      expect(names.any? { |n| n.end_with?(" ready?") }).to be(true)
      expect(names.any? { |n| n.end_with?(" bang!") }).to be(true)
      expect(names.any? { |n| n.end_with?(" []") }).to be(true)
      expect(names.any? { |n| n.end_with?(" []=") }).to be(true)

      Rack::MiniProfiler.unprofile_method(target_class, :+)
      Rack::MiniProfiler.unprofile_method(target_class, :[])
      Rack::MiniProfiler.unprofile_method(target_class, :[]=)
      leftover_helpers =
        target_class
          .private_instance_methods(false)
          .select { |m| m.to_s.start_with?("__mini_profiler_label_") }
      expect(leftover_helpers).to be_empty
      expect(obj + "?").to eq("hi?")
    end

    it "preserves private and protected visibility and avoids double profiling" do
      Rack::MiniProfiler.profile_method(target_class, :secret)
      Rack::MiniProfiler.profile_method(target_class, :secret) # idempotent
      Rack::MiniProfiler.profile_method(target_class, :guarded)

      expect(target_class.private_method_defined?(:secret)).to be(true)
      expect(target_class.protected_method_defined?(:guarded)).to be(true)

      context = Rack::MiniProfiler.create_current
      obj = target_class.new
      expect(obj.call_secret(4)).to eq(5)
      expect(obj.call_guarded(target_class.new, 7)).to eq(14)
      expect(context.current_timer[:children].size).to eq(2)

      Rack::MiniProfiler.unprofile_method(target_class, :secret)
      Rack::MiniProfiler.unprofile_method(target_class, :guarded)
      expect(target_class.private_method_defined?(:secret)).to be(true)
      expect(target_class.protected_method_defined?(:guarded)).to be(true)
      expect(obj.call_secret(4)).to eq(5)
    end

    it "supports counter_method and uncounter_method" do
      Rack::MiniProfiler.counter_method(target_class, :compute) { |a, *| "cnt:#{a}" }
      context = Rack::MiniProfiler.create_current
      obj = target_class.new

      expect(obj.compute(5, 6)).to eq(11)
      expect(context.page_struct[:custom_timing_stats]["cnt:5"][:count]).to eq(1)

      Rack::MiniProfiler.uncounter_method(target_class, :compute)
      expect(obj.compute(5, 6)).to eq(11)
      expect(context.page_struct[:custom_timing_stats]["cnt:5"][:count]).to eq(1)
    end
  end

  describe "DB patch unprofiled fast paths" do
    it "forwards PG patches when unprofiled and records SQL when profiled" do
      [false, true].each do |use_prepend|
        result_class =
          Class.new do
            def each
              yield(:row) if block_given?
              self
            end

            def values
              [[1]]
            end
          end

        connection_class =
          Class.new do
            define_method(:exec) { |_sql, _binds = nil| result_class.new }
            alias_method :exec_params, :exec
            alias_method :exec_prepared, :exec
            alias_method :async_exec, :exec
          end

        stub_const("PG", Module.new)
        PG.const_set(:VERSION, "1.5.0")
        PG.const_set(:Result, result_class)
        PG.const_set(:Connection, connection_class)

        patch_file =
          if use_prepend
            "../../lib/patches/db/pg/prepend.rb"
          else
            "../../lib/patches/db/pg/alias_method.rb"
          end
        load File.expand_path(patch_file, __dir__)

        conn = PG::Connection.new
        sql = "SELECT $1"
        binds = [1]
        res = result_class.new
        Rack::MiniProfiler.current = nil

        expect(conn.exec(sql)).to be_a(result_class)
        expect(conn.exec_params(sql, binds)).to be_a(result_class)
        expect(conn.exec_prepared("stmt", binds)).to be_a(result_class)
        expect(conn.async_exec(sql)).to be_a(result_class)
        unprofiled_row = nil
        expect(res.each { |r| unprofiled_row = r }).to equal(res)
        expect(unprofiled_row).to eq(:row)
        expect(res.values).to eq([[1]])

        # Profiled path records SQL and reader duration
        context = Rack::MiniProfiler.create_current
        profiled_res = conn.exec_params(sql, binds)
        expect(context.page_struct[:sql_count]).to eq(1)
        expect(context.current_timer[:sql_timings].first[:formatted_command_string]).to eq(sql)
        yielded = nil
        profiled_res.each { |r| yielded = r }
        expect(yielded).to eq(:row)
        expect(profiled_res.values).to eq([[1]])
      end
    end

    it "forwards Mysql2 patches when unprofiled and records SQL when profiled" do
      [false, true].each do |use_prepend|
        result_class =
          Class.new do
            def each
              yield(:row) if block_given?
              self
            end
          end

        client_class =
          Class.new do
            define_method(:query) { |_sql, _opts = nil, symbolize_keys: false| result_class.new }
          end

        stub_const("Mysql2", Module.new)
        Mysql2.const_set(:Result, result_class)
        Mysql2.const_set(:Client, client_class)

        patch_file =
          if use_prepend
            "../../lib/patches/db/mysql2/prepend.rb"
          else
            "../../lib/patches/db/mysql2/alias_method.rb"
          end
        load File.expand_path(patch_file, __dir__)

        client = Mysql2::Client.new
        sql = "SELECT 1"
        res = result_class.new
        Rack::MiniProfiler.current = nil

        expect(client.query(sql, symbolize_keys: true)).to be_a(result_class)
        unprofiled_row = nil
        expect(res.each { |r| unprofiled_row = r }).to equal(res)
        expect(unprofiled_row).to eq(:row)

        context = Rack::MiniProfiler.create_current
        profiled_res = client.query(sql, symbolize_keys: true)
        expect(context.page_struct[:sql_count]).to eq(1)
        expect(context.current_timer[:sql_timings].first[:formatted_command_string]).to eq(sql)
        yielded = nil
        profiled_res.each { |r| yielded = r }
        expect(yielded).to eq(:row)
      end
    end

    it "forwards ActiveRecordInstrumentation#log when unprofiled and records SQL when profiled" do
      require "active_record"
      require_relative "../../lib/patches/db/activerecord"

      adapter_class =
        Class.new do
          def adapter_name
            "PostgreSQL"
          end

          def run_query(...)
            log(...)
          end

          protected

          def log(sql, _name = nil, _binds = [], async: false)
            block_given? ? yield(sql) : sql
          end

          include Rack::MiniProfiler::ActiveRecordInstrumentation
        end

      adapter = adapter_class.new
      sql = "SELECT 1"
      binds = []
      Rack::MiniProfiler.current = nil

      expect(adapter.run_query(sql, "Load", binds)).to eq(sql)
      expect(adapter.run_query(sql, "Load", binds, async: false) { |s| [:unprofiled, s] }).to eq(
        [:unprofiled, sql],
      )

      context = Rack::MiniProfiler.create_current
      res = adapter.run_query(sql, "Load", binds, async: false) { |s| [:ran, s] }
      expect(res).to eq([:ran, sql])
      expect(context.page_struct[:sql_count]).to eq(1)
      expect(context.current_timer[:sql_timings].first[:formatted_command_string]).to eq(sql)
    end
  end
end
