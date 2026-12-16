# frozen_string_literal: true

describe Rack::MiniProfiler::RedisStore do
  let(:config) { Rack::MiniProfiler::Config.default }
  let(:page_class) { Rack::MiniProfiler::TimerStruct::Page }
  let(:store) { Rack::MiniProfiler::RedisStore.new(db: 2, expires_in: 4) }

  before { store.send(:redis).flushdb }

  let(:page_structs) do
    [Rack::MiniProfiler::TimerStruct::Page.new({}), Rack::MiniProfiler::TimerStruct::Page.new({})]
  end

  it_behaves_like "flamegraph history" do
    it "skips evicted pages without reading their payloads" do
      store.save(graph)
      store.send(:redis).del("#{store.prefix}:page:#{graph[:id]}")
      expect(store.flamegraphs("alice")).to be_empty
    end

    it "expires old entries even when a newer capture keeps the index alive" do
      allow(store).to receive(:wall_time).and_return(100)
      store.save(graph)
      allow(store).to receive(:wall_time).and_return(105)
      graph[:id] = "new"
      store.save(graph)
      expect(store.flamegraphs("alice").map { |row| row[:id] }).to eq(["new"])
    end
  end

  include_examples "snapshots storage", Rack::MiniProfiler::RedisStore.new(db: 2, expires_in: 4)

  context "establishing a connection to something other than the default" do
    describe "connection" do
      it "can still store the resulting value" do
        page_struct = Rack::MiniProfiler::TimerStruct::Page.new({})
        page_struct[:id] = "XYZ"
        page_struct[:random] = "random"
        store.save(page_struct)
      end

      it "uses the correct db" do
        # redis is private, and possibly should remain so?
        redis = store.send(:redis)
        client = redis.respond_to?(:_client) ? redis._client : redis.client
        expect(client.db).to eq(2)
      end
    end
  end

  context "passing in a Redis connection" do
    describe "connection" do
      it "uses the passed in object rather than creating a new one" do
        connection = instance_double("redis-connection")
        store = Rack::MiniProfiler::RedisStore.new(connection: connection)

        expect(connection).to receive(:get)
        expect(Redis).not_to receive(:new)
        store.load("XYZ")
      end
    end
  end

  context "page struct" do
    describe "storage" do
      it "can store a PageStruct and retrieve it" do
        page = page_structs.first
        page[:id] = "XYZ"
        page[:random] = "random"
        page[:custom_fields] = { "field" => "value" }
        page[:flamegraph] = { "samples" => 3 }
        page.root.add_sql("SELECT 1", 1, page, nil, true)
        store.save(page)

        loaded = store.load(page[:id])
        expect(loaded[:random]).to eq("random")
        expect(loaded[:id]).to eq("XYZ")
        expect(loaded[:custom_fields]).to eq(page[:custom_fields])
        expect(loaded[:flamegraph]).to eq(page[:flamegraph])
        expect(loaded.root[:sql_timings].first[:formatted_command_string]).to eq("SELECT 1")
      end

      it "deletes corrupt or non-page JSON values on load" do
        redis = store.send(:redis)
        key = "#{store.prefix}:page:XYZ"
        ["{", "[]", "{}"].each do |raw|
          redis.set(key, raw)
          expect(store.load("XYZ")).to be_nil
          expect(redis.get(key)).to be_nil
        end
      end

      it "can list unviewed items for a user" do
        page_structs.each do |page_struct|
          store.save(page_struct)
          store.set_unviewed("a", page_struct[:id])
        end

        expect(store.get_unviewed_ids("a")).to match_array(
          page_structs.map { |page_struct| page_struct[:id] },
        )
      end

      it "can set all unviewed items for a user" do
        page_structs.each { |page_struct| store.save(page_struct) }
        expect(store.get_unviewed_ids("a")).to be_empty

        store.set_all_unviewed("a", page_structs.map { |page_struct| page_struct[:id] })

        expect(store.get_unviewed_ids("a")).to match_array(
          page_structs.map { |page_struct| page_struct[:id] },
        )
      end

      it "can set an item to viewed once it is unviewed" do
        page_structs.each do |page_struct|
          store.save(page_struct)
          store.set_unviewed("a", page_struct[:id])
        end

        store.set_viewed("a", page_structs.first[:id])
        expect(store.get_unviewed_ids("a")).to match_array(
          page_structs.drop(1).map { |page_struct| page_struct[:id] },
        )
      end
    end
  end

  describe "#get_unviewed_ids" do
    let(:expired_record_key) { "xyz098" }
    let(:user) { 1234 }

    it "onlies return ids for keys that are not expired" do
      # Simulate a record which will expire
      store.save(page_structs.first)
      store.set_unviewed(user, page_structs.first[:id])

      # Store has an expiration of 4, so wait a bit before adding the second struct
      sleep(2)

      # Simulate adding a record before the first page struct expires
      store.save(page_structs.last)
      store.set_unviewed(user, page_structs.last[:id])

      # Let the first page struct expire
      sleep(2)

      # By now, the first struct should have expired and should no longer be returned
      expect(store.get_unviewed_ids(user)).to eq([page_structs.last[:id]])
    end

    it "does not depend on CLOCK_MONOTONIC across hosts or reboots" do
      store.save(page_structs.first)
      clock_travel(100.0) { store.set_unviewed(user, page_structs.first[:id]) }

      # Simulate a second server with a much higher monotonic uptime
      clock_travel(100_000_000.0) do
        expect(store.get_unviewed_ids(user)).to eq([page_structs.first[:id]])
      end

      # Simulate a reboot where monotonic clock resets near zero
      clock_travel(1.0) { expect(store.get_unviewed_ids(user)).to eq([page_structs.first[:id]]) }
    end

    it "expires unviewed ids using wall-clock time without colliding with legacy v1 keys" do
      base_time = 1_700_000_000.0
      allow(store).to receive(:wall_time).and_return(base_time)

      store.save(page_structs.first)
      store.set_all_unviewed(user, [page_structs.first[:id]])

      # Legacy v1 sorted set with monotonic scores remains untouched for old nodes during rolling upgrades
      legacy_key = "#{store.prefix}-#{user}-v1"
      store.send(:redis).zadd(legacy_key, 500_000, "legacy-id")

      expect(store.get_unviewed_ids(user)).to eq([page_structs.first[:id]])
      expect(store.send(:redis).zrange(legacy_key, 0, -1)).to eq(["legacy-id"])

      allow(store).to receive(:wall_time).and_return(base_time + 10)
      expect(store.get_unviewed_ids(user)).to eq([])
    end

    it "handles Redis TTL sentinels (-2 missing and -1 no expiry) cleanly" do
      base_time = 1_700_000_000.0
      allow(store).to receive(:wall_time).and_return(base_time)

      # Missing key (TTL == -2) is not added to the unviewed set
      store.set_unviewed(user, "missing-id")
      expect(store.get_unviewed_ids(user)).to eq([])

      # Key without expiration (TTL == -1) falls back to @expires_in_seconds
      store.send(:redis).set("#{store.prefix}:page:no-ttl-id", "payload")
      store.set_unviewed(user, "no-ttl-id")
      expect(store.get_unviewed_ids(user)).to eq(["no-ttl-id"])

      allow(store).to receive(:wall_time).and_return(base_time + 5)
      expect(store.get_unviewed_ids(user)).to eq([])
    end
  end

  describe "allowed_tokens" do
    it "does not delete tokens when looking up a similarly named page" do
      tokens = store.allowed_tokens

      expect(store.load("-key1")).to be_nil
      expect(store.allowed_tokens).to eq(tokens)
    end

    it "returns tokens" do
      store.flush_tokens

      tokens = store.allowed_tokens
      expect(tokens.length).to eq(1)
      store.simulate_expire

      new_tokens = store.allowed_tokens
      expect(new_tokens.length).to eq(2)
      expect((new_tokens - tokens).length).to eq(1)
    end
  end

  describe "data resilience on upgrade" do
    before { store.send(:redis).sadd("MPRedisStore-bob-v", "test") }

    it "handles set_viewed" do
      store.set_viewed("bob", "x")
    end

    it "handles get_unviewed_ids" do
      store.get_unviewed_ids("bob")
    end

    it "handles set_unviewed" do
      page_struct = Rack::MiniProfiler::TimerStruct::Page.new({})
      page_struct[:id] = "XYZ"
      store.save(page_struct)

      store.set_unviewed("bob", "XYZ")
    end
  end

  describe "diagnostics" do
    it "returns useful info" do
      res = store.diagnostics("a")
      expected =
        "Redis prefix: MPRedisStore\nRedis location: localhost:6379 db: 2\nunviewed_ids: []\n"
      expect(res).to eq(expected)
    end
  end

  describe "#fetch_snapshots_group" do
    # testing implementation details; feel free to remove
    # if/when it becomes irrelevant
    it "deletes corrupt/invalid snapshots" do
      config.max_snapshots_per_group = 3
      page1 = page_class.new({}).tap { |s| s[:root].record_time(1.0) }
      store.push_snapshot(page1, "group1", config)

      page2 = page_class.new({}).tap { |s| s[:root].record_time(2.0) }
      store.push_snapshot(page2, "group1", config)

      snapshots = store.fetch_snapshots_group("group1")
      expect(snapshots.map { |s| s[:id] }).to contain_exactly(page1[:id], page2[:id])
      overview = store.snapshots_overview
      expect(overview.size).to eq(1)
      expect(overview.first[:worst_score]).to eq(2.0)

      redis = store.send(:redis)
      redis.hset(store.send(:group_snapshot_hash_key, "group1"), page2[:id], "{")

      snapshots = store.fetch_snapshots_group("group1")
      expect(snapshots.map { |s| s[:id] }).to contain_exactly(page1[:id])

      overview = store.snapshots_overview
      expect(overview.size).to eq(1)
      expect(overview.first[:worst_score]).to eq(1.0)

      redis.hset(store.send(:group_snapshot_hash_key, "group1"), page1[:id], "[]")

      snapshots = store.fetch_snapshots_group("group1")
      expect(snapshots.size).to eq(0)

      overview = store.snapshots_overview
      expect(overview.size).to eq(0)
      expect(redis.hgetall(store.send(:group_snapshot_hash_key, "group1"))).to eq({})
      expect(redis.zrange(store.send(:group_snapshot_zset_key, "group1"), 0, -1)).to eq([])
    end
  end

  describe "#load_snapshot" do
    # testing some implementation details feel free to remove if this
    # becomes irrelevant
    it "deletes corrupt/invalid snapshots" do
      store.send(:wipe_snapshots_data)

      corrupt_page = Rack::MiniProfiler::TimerStruct::Page.new({})
      corrupt_page[:id] = "group1"
      corrupt_page[:root].record_time(100)
      store.push_snapshot(corrupt_page, "group1", Rack::MiniProfiler::Config.default)

      redis = store.send(:redis)
      redis.hset(store.send(:group_snapshot_hash_key, "group1"), corrupt_page[:id], "{}")

      loaded = store.load_snapshot(corrupt_page[:id], "group1")
      expect(loaded).to eq(nil)
      overview = store.snapshots_overview
      expect(overview.size).to eq(0)
      snapshots = store.fetch_snapshots_group("group1")
      expect(snapshots.size).to eq(0)
      expect(redis.hgetall(store.send(:group_snapshot_hash_key, "group1"))).to eq({})
      expect(redis.zrange(store.send(:group_snapshot_zset_key, "group1"), 0, -1)).to eq([])
    end
  end

  describe "script caching and unviewed batching" do
    def stub_cold_script_cache(redis)
      loaded_shas = {}
      eval_calls = 0

      allow(redis).to receive(:evalsha).and_wrap_original do |method, sha, *args, **kwargs|
        unless loaded_shas[sha]
          raise Redis::CommandError, "NOSCRIPT No matching script. Please use EVAL."
        end
        method.call(sha, *args, **kwargs)
      end

      allow(redis).to receive(:eval).and_wrap_original do |method, script, *args, **kwargs|
        eval_calls += 1
        loaded_shas[Digest::SHA1.hexdigest(script)] = true
        method.call(script, *args, **kwargs)
      end

      [loaded_shas, -> { eval_calls }, -> { eval_calls = 0 }]
    end

    it "handles mixed TTLs via cached Lua scripts and empty arrays via DEL in set_all_unviewed" do
      base_time = 1_700_000_000.0
      allow(store).to receive(:wall_time).and_return(base_time)

      redis = store.send(:redis)
      loaded_shas, eval_calls, reset_eval_calls = stub_cold_script_cache(redis)

      page1, page2 = page_structs
      store.save(page1)
      store.save(page2)
      redis.set("#{store.prefix}:page:no-ttl", "payload")

      # Cold script cache triggers NOSCRIPT fallback once; subsequent call hits evalsha directly.
      loaded_shas.clear
      reset_eval_calls.call
      store.set_unviewed("u", page1[:id])
      expect(eval_calls.call).to eq(1)
      store.set_unviewed("u", page2[:id])
      expect(eval_calls.call).to eq(1)
      expect(store.get_unviewed_ids("u")).to contain_exactly(page1[:id], page2[:id])

      # Score for positive TTL is now + ttl; score for -1 TTL is now + expires_in; missing (-2) is skipped.
      loaded_shas.clear
      reset_eval_calls.call
      store.set_all_unviewed("u", [page1[:id], "no-ttl", "missing"])
      expect(eval_calls.call).to eq(1)
      expect(store.get_unviewed_ids("u")).to contain_exactly(page1[:id], "no-ttl")
      user_key = store.send(:user_key, "u")
      expect(redis.zscore(user_key, "no-ttl")).to eq(base_time + 4)
      expect(redis.zscore(user_key, page1[:id])).to be_within(1).of(base_time + 4)
      expect(redis.zscore(user_key, "missing")).to be_nil

      # Second call uses cached evalsha without falling back to eval.
      store.set_all_unviewed("u", [page1[:id], page2[:id]])
      expect(eval_calls.call).to eq(1)
      expect(store.get_unviewed_ids("u")).to contain_exactly(page1[:id], page2[:id])

      # All missing ids delete the existing sorted set cleanly without leaving a key behind.
      store.set_all_unviewed("u", %w[missing-1 missing-2])
      expect(store.get_unviewed_ids("u")).to eq([])
      expect(redis.exists?(user_key)).to be(false)

      # Empty array deletes directly without invoking Lua scripting.
      store.set_unviewed("u", page1[:id])
      expect(redis).not_to receive(:eval)
      expect(redis).not_to receive(:evalsha)
      store.set_all_unviewed("u", [])
      expect(store.get_unviewed_ids("u")).to eq([])
    end

    it "falls back to multi-round-trip commands on CROSSSLOT and remembers the failure" do
      base_time = 1_700_000_000.0
      allow(store).to receive(:wall_time).and_return(base_time)

      redis = store.send(:redis)
      page1, page2 = page_structs
      store.save(page1)
      store.save(page2)
      redis.set("#{store.prefix}:page:no-ttl", "payload")

      evalsha_calls = 0
      allow(redis).to receive(:evalsha) do
        evalsha_calls += 1
        raise Redis::CommandError, "CROSSSLOT Keys in request don't hash to the same slot"
      end
      expect(redis).not_to receive(:eval)

      store.set_unviewed("u", page1[:id])
      expect(evalsha_calls).to eq(1)
      expect(store.get_unviewed_ids("u")).to eq([page1[:id]])

      # Subsequent calls skip Lua altogether and produce identical results.
      store.set_unviewed("u", "no-ttl")
      store.set_unviewed("u", "missing")
      expect(evalsha_calls).to eq(1)
      expect(store.get_unviewed_ids("u")).to contain_exactly(page1[:id], "no-ttl")

      user_key = store.send(:user_key, "u")
      expect(redis.zscore(user_key, "no-ttl")).to eq(base_time + 4)
      expect(redis.zscore(user_key, page1[:id])).to be_within(1).of(base_time + 4)
      expect(redis.zscore(user_key, "missing")).to be_nil

      store.set_all_unviewed("u", [page2[:id], "no-ttl", "missing"])
      expect(evalsha_calls).to eq(1)
      expect(store.get_unviewed_ids("u")).to contain_exactly(page2[:id], "no-ttl")
      expect(redis.zscore(user_key, "no-ttl")).to eq(base_time + 4)
      expect(redis.zscore(user_key, page2[:id])).to be_within(1).of(base_time + 4)

      store.set_all_unviewed("u", %w[missing-1 missing-2])
      expect(store.get_unviewed_ids("u")).to eq([])
      expect(redis.exists?(user_key)).to be(false)
    end

    it "falls back on NOPERM during set_all_unviewed (including after NOSCRIPT) and remembers it" do
      base_time = 1_700_000_000.0
      allow(store).to receive(:wall_time).and_return(base_time)

      redis = store.send(:redis)
      page1, page2 = page_structs
      store.save(page1)
      store.save(page2)
      redis.set("#{store.prefix}:page:no-ttl", "payload")

      evalsha_calls = 0
      eval_calls = 0
      allow(redis).to receive(:evalsha) do
        evalsha_calls += 1
        raise Redis::CommandError, "NOSCRIPT No matching script. Please use EVAL."
      end
      allow(redis).to receive(:eval) do
        eval_calls += 1
        raise Redis::CommandError, "NOPERM this user has no permissions to run the 'eval' command"
      end

      store.set_all_unviewed("u", [page1[:id], "no-ttl", "missing"])
      expect(evalsha_calls).to eq(1)
      expect(eval_calls).to eq(1)
      expect(store.get_unviewed_ids("u")).to contain_exactly(page1[:id], "no-ttl")

      user_key = store.send(:user_key, "u")
      expect(redis.zscore(user_key, "no-ttl")).to eq(base_time + 4)
      expect(redis.zscore(user_key, page1[:id])).to be_within(1).of(base_time + 4)

      # Subsequent set_unviewed and set_all_unviewed go straight to the fallback.
      store.set_unviewed("u", page2[:id])
      store.set_all_unviewed("u", [page2[:id]])
      expect(evalsha_calls).to eq(1)
      expect(eval_calls).to eq(1)
      expect(store.get_unviewed_ids("u")).to eq([page2[:id]])
    end

    it "propagates Redis::CommandError on empty-ids DEL without fallback or disabling Lua" do
      redis = store.send(:redis)
      page1 = page_structs.first
      store.save(page1)

      del_calls = 0
      allow(redis).to receive(:del) do
        del_calls += 1
        raise Redis::CommandError, "READONLY You can't write against a read only replica."
      end
      expect(store).not_to receive(:set_all_unviewed_without_lua)

      expect { store.set_all_unviewed("u", []) }.to raise_error(Redis::CommandError, /READONLY/)
      expect(del_calls).to eq(1)

      # Lua remains enabled after a DEL failure on empty ids.
      allow(redis).to receive(:del).and_call_original
      expect(redis).to receive(:evalsha).and_call_original
      store.set_unviewed("u", page1[:id])
      expect(store.get_unviewed_ids("u")).to eq([page1[:id]])
    end

    it "propagates Redis::CommandError from latched non-Lua fallbacks without replay" do
      redis = store.send(:redis)
      page1 = page_structs.first
      store.save(page1)

      # Latch @unviewed_lua_disabled via a CROSSSLOT failure on evalsha.
      allow(redis).to receive(:evalsha).and_raise(
        Redis::CommandError,
        "CROSSSLOT Keys in request don't hash to the same slot",
      )
      store.set_unviewed("u", page1[:id])

      # A failure in set_unviewed_without_lua must propagate without replaying.
      ttl_calls = 0
      allow(redis).to receive(:ttl) do
        ttl_calls += 1
        raise Redis::CommandError, "OOM command not allowed"
      end
      expect { store.set_unviewed("u", page1[:id]) }.to raise_error(Redis::CommandError, /OOM/)
      expect(ttl_calls).to eq(1)

      # A failure in set_all_unviewed_without_lua must propagate without replaying.
      pipelined_calls = 0
      allow(redis).to receive(:pipelined) do
        pipelined_calls += 1
        raise Redis::CommandError, "OOM command not allowed"
      end
      expect { store.set_all_unviewed("u", [page1[:id]]) }.to raise_error(
        Redis::CommandError,
        /OOM/,
      )
      expect(pipelined_calls).to eq(1)
    end

    it "counts snapshot sampling locally without contacting Redis and randomizes initial phase" do
      redis = store.send(:redis)
      expect(redis).not_to receive(:eval)
      expect(redis).not_to receive(:evalsha)
      expect(redis).not_to receive(:incr)

      # A fresh worker with initial phase period - 1 samples on its very first request.
      early_store = Rack::MiniProfiler::RedisStore.new(connection: redis, expires_in: 4)
      expect(early_store).to receive(:rand).with(5).once.and_return(4)
      expect(Array.new(7) { early_store.should_take_snapshot?(5) }).to eq(
        [true, false, false, false, false, true, false],
      )

      # A fresh worker with initial phase 0 samples on its period-th request.
      late_store = Rack::MiniProfiler::RedisStore.new(connection: redis, expires_in: 4)
      expect(late_store).to receive(:rand).with(5).once.and_return(0)
      expect(Array.new(6) { late_store.should_take_snapshot?(5) }).to eq(
        [false, false, false, false, true, false],
      )

      # Unstubbed fresh store samples exactly once in any `period` consecutive calls.
      unbiased_store = Rack::MiniProfiler::RedisStore.new(connection: redis, expires_in: 4)
      expect(Array.new(5) { unbiased_store.should_take_snapshot?(5) }.count(true)).to eq(1)
      expect(Array.new(5) { unbiased_store.should_take_snapshot?(5) }.count(true)).to eq(1)

      # period == 1 always samples without needing rand.
      always_store = Rack::MiniProfiler::RedisStore.new(connection: redis, expires_in: 4)
      expect(always_store.should_take_snapshot?(1)).to eq(true)
      expect(always_store.should_take_snapshot?(1)).to eq(true)
    end

    it "reflects flush_tokens immediately in allowed_tokens" do
      tokens = store.allowed_tokens
      store.flush_tokens
      refreshed = store.allowed_tokens
      expect(refreshed.length).to eq(1)
      expect(refreshed).not_to eq(tokens)
    end

    it "uses cached Lua scripts via evalsha with NOSCRIPT fallback for snapshots" do
      redis = store.send(:redis)
      loaded_shas, eval_calls, reset_eval_calls = stub_cold_script_cache(redis)

      page1, page2 = page_structs
      page1[:root].record_time(10.0)
      page2[:root].record_time(20.0)
      store.save(page1)
      store.save(page2)

      # Cold cache triggers NOSCRIPT fallback to eval; subsequent call hits evalsha directly.
      loaded_shas.clear
      reset_eval_calls.call
      store.push_snapshot(page1, "g1", config)
      expect(eval_calls.call).to eq(1)
      store.push_snapshot(page2, "g1", config)
      expect(eval_calls.call).to eq(1)

      loaded_shas.clear
      reset_eval_calls.call
      expect(store.fetch_snapshots_overview["g1"][:snapshots_count]).to eq(2)
      expect(eval_calls.call).to eq(1)
      expect(store.fetch_snapshots_overview["g1"][:snapshots_count]).to eq(2)
      expect(eval_calls.call).to eq(1)

      loaded_shas.clear
      reset_eval_calls.call
      redis.hset(store.send(:group_snapshot_hash_key, "g1"), page1[:id], "{")
      store.fetch_snapshots_group("g1")
      expect(eval_calls.call).to eq(1)
      redis.hset(store.send(:group_snapshot_hash_key, "g1"), page2[:id], "{")
      store.fetch_snapshots_group("g1")
      expect(eval_calls.call).to eq(1)
    end

    it "returns an empty overview without evaluating Lua when no snapshot groups exist" do
      expect(store.send(:redis)).not_to receive(:evalsha)
      expect(store.send(:redis)).not_to receive(:eval)
      expect(store.fetch_snapshots_overview).to eq({})
    end
  end
end

describe "Rack::MiniProfiler::RedisStore round-trip invariants" do
  let(:counting_redis_class) do
    Class.new do
      attr_reader :rtts

      def initialize(redis)
        @redis = redis
        @rtts = 0
      end

      def reset_rtts!
        @rtts = 0
      end

      def pipelined(&block)
        @rtts += 1
        @redis.pipelined(&block)
      end

      def multi(&block)
        @rtts += 1
        @redis.multi(&block)
      end

      def method_missing(name, *args, **kwargs, &block)
        @rtts += 1
        @redis.public_send(name, *args, **kwargs, &block)
      end

      def respond_to_missing?(name, include_private = false)
        @redis.respond_to?(name, include_private) || super
      end
    end
  end

  let(:raw_redis) { Redis.new(db: 2) }
  let(:counting_redis) { counting_redis_class.new(raw_redis) }
  let(:perf_prefix) { "MPPerfTest-#{SecureRandom.hex(6)}" }
  let(:store) do
    Rack::MiniProfiler::RedisStore.new(
      connection: counting_redis,
      prefix: perf_prefix,
      expires_in: 60,
    )
  end

  after do
    keys = raw_redis.keys("#{perf_prefix}*")
    raw_redis.del(*keys) unless keys.empty?
  end

  def make_page(id)
    page = Rack::MiniProfiler::TimerStruct::Page.new({})
    page[:id] = id
    page[:user] = "alice"
    page
  end

  it "uses minimal Redis round trips for unviewed tracking and zero RTTs for snapshot sampling" do
    ids = Array.new(20) { |i| format("page-%02d", i) }
    ids.each { |id| store.save(make_page(id)) }
    fresh = make_page("page-fresh")
    store.save(fresh)

    # Warm Lua script cache
    store.set_unviewed("alice", fresh[:id])
    store.set_all_unviewed("alice", ids)

    counting_redis.reset_rtts!
    store.set_unviewed("alice", fresh[:id])
    expect(counting_redis.rtts).to eq(1)

    counting_redis.reset_rtts!
    store.set_all_unviewed("alice", ids)
    expect(counting_redis.rtts).to eq(1)

    counting_redis.reset_rtts!
    expect(store.get_unviewed_ids("alice")).to match_array(ids)
    expect(counting_redis.rtts).to eq(1)

    counting_redis.reset_rtts!
    store.should_take_snapshot?(5)
    expect(counting_redis.rtts).to eq(0)

    # Full profiled request sequence with 20 existing unviewed ids triggering trim:
    # save (1) + set_unviewed (1) + get_unviewed_ids (1) + set_all_unviewed (1) = 4 RTTs
    counting_redis.reset_rtts!
    store.save(fresh)
    store.set_unviewed("alice", fresh[:id])
    all = ([fresh[:id]] + store.get_unviewed_ids("alice")).uniq
    expect(all.size).to eq(21)
    store.set_all_unviewed("alice", all[0...20])
    expect(counting_redis.rtts).to eq(4)
  end
end
