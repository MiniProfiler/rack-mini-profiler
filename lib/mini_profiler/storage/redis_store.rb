# frozen_string_literal: true

require "digest"
require "securerandom"

module Rack
  class MiniProfiler
    class RedisStore < AbstractStore
      attr_reader :prefix

      EXPIRES_IN_SECONDS = 60 * 60 * 24

      def initialize(args = nil)
        @args = args || {}
        @prefix = @args.delete(:prefix) || "MPRedisStore"
        @redis_connection = @args.delete(:connection)
        @expires_in_seconds = @args.delete(:expires_in) || EXPIRES_IN_SECONDS
        @unviewed_lua_disabled = false
        @snapshots_cycle = nil
        @snapshots_cycle_lock = Mutex.new
      end

      def save(page_struct)
        result =
          redis.setex prefixed_id(page_struct[:id]),
                      @expires_in_seconds,
                      page_struct.to_storage_json
        return false if result == false

        index_flamegraph(page_struct) do |owner, summary|
          now, key = wall_time, flamegraphs_key(owner)
          redis.multi do |tx|
            tx.zremrangebyscore(key, "-inf", now)
            tx.zadd(key, now + @expires_in_seconds, ::JSON.generate(summary))
            tx.expire(key, @expires_in_seconds)
          end
        end
        result
      end

      def load(id)
        key = prefixed_id(id)
        raw = redis.get key
        return if raw.nil?

        page = TimerStruct::Page.from_storage_json(raw)
        redis.del(key) unless page
        page
      end

      def flamegraphs(user)
        return [] unless (target = TimerStruct::Page.owner(user))
        key = flamegraphs_key(target)
        redis.zremrangebyscore(key, "-inf", wall_time)
        rows = redis.zrange(key, 0, -1).filter_map { |raw| parse_flamegraph_summary(raw) }
        return [] if rows.empty?

        # A page can be evicted before the index expires. Check keys, not payloads.
        ttls = redis.pipelined { |pipe| rows.each { |row| pipe.ttl(prefixed_id(row[:id])) } }
        rows.reject.with_index { |_, i| ttls[i] == -2 }
      end

      SET_UNVIEWED_LUA = <<~LUA
        local user_key = KEYS[1]
        local page_key = KEYS[2]
        local id = ARGV[1]
        local now = tonumber(ARGV[2])
        local expires_in = tonumber(ARGV[3])
        local ttl = redis.call("TTL", page_key)
        if ttl >= 0 then
          redis.call("ZADD", user_key, now + ttl, id)
        elseif ttl == -1 then
          redis.call("ZADD", user_key, now + expires_in, id)
        end
        redis.call("EXPIRE", user_key, ARGV[3])
      LUA

      SET_UNVIEWED_LUA_SHA = Digest::SHA1.hexdigest(SET_UNVIEWED_LUA)

      def set_unviewed(user, id)
        return set_unviewed_without_lua(user, id) if @unviewed_lua_disabled

        begin
          cached_redis_eval(
            SET_UNVIEWED_LUA,
            SET_UNVIEWED_LUA_SHA,
            keys: [user_key(user), prefixed_id(id)],
            argv: [id.to_s, wall_time.to_s, @expires_in_seconds.to_s],
          )
        rescue ::Redis::CommandError
          @unviewed_lua_disabled = true
          set_unviewed_without_lua(user, id)
        end
      end

      SET_ALL_UNVIEWED_LUA = <<~LUA
        local user_key = KEYS[1]
        local now = tonumber(ARGV[1])
        local expires_in = tonumber(ARGV[2])
        redis.call("DEL", user_key)
        local added = false
        for i = 2, #KEYS do
          local ttl = redis.call("TTL", KEYS[i])
          if ttl >= 0 then
            redis.call("ZADD", user_key, now + ttl, ARGV[i + 1])
            added = true
          elseif ttl == -1 then
            redis.call("ZADD", user_key, now + expires_in, ARGV[i + 1])
            added = true
          end
        end
        if added then
          redis.call("EXPIRE", user_key, ARGV[2])
        end
      LUA

      SET_ALL_UNVIEWED_LUA_SHA = Digest::SHA1.hexdigest(SET_ALL_UNVIEWED_LUA)

      def set_all_unviewed(user, ids)
        key = user_key(user)
        return redis.del(key) if ids.empty?
        return set_all_unviewed_without_lua(user, ids) if @unviewed_lua_disabled

        keys = Array.new(ids.size + 1)
        argv = Array.new(ids.size + 2)
        keys[0] = key
        argv[0] = wall_time.to_s
        argv[1] = @expires_in_seconds.to_s
        ids.each_with_index do |id, i|
          keys[i + 1] = prefixed_id(id)
          argv[i + 2] = id.to_s
        end

        begin
          cached_redis_eval(SET_ALL_UNVIEWED_LUA, SET_ALL_UNVIEWED_LUA_SHA, keys: keys, argv: argv)
        rescue ::Redis::CommandError
          @unviewed_lua_disabled = true
          set_all_unviewed_without_lua(user, ids)
        end
      end

      def set_viewed(user, id)
        redis.zrem(user_key(user), id)
      end

      # Remove expired ids from the unviewed sorted set and return the remaining ids
      def get_unviewed_ids(user)
        key = user_key(user)
        now = wall_time
        _, ids =
          redis.pipelined do |pipe|
            pipe.zremrangebyscore(key, "-inf", now)
            pipe.zrevrangebyscore(key, "+inf", "-inf")
          end
        ids
      end

      def diagnostics(user)
        client = (redis.respond_to? :_client) ? redis._client : redis.client
        "Redis prefix: #{@prefix}
Redis location: #{client.host}:#{client.port} db: #{client.db}
unviewed_ids: #{get_unviewed_ids(user)}
"
      end

      def flush_tokens
        redis.del("#{@prefix}-key1", "#{@prefix}-key1_old", "#{@prefix}-key2")
      end

      # Only used for testing
      def simulate_expire
        redis.del("#{@prefix}-key1")
      end

      def allowed_tokens
        key1, key1_old, key2 =
          redis.mget("#{@prefix}-key1", "#{@prefix}-key1_old", "#{@prefix}-key2")

        return [key1, key2].compact if key1 && (key1.length == 32)

        timeout = Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE

        # TODO  this could be moved to lua to correct a concurrency flaw
        # it is not critical cause worse case some requests will miss profiling info

        # no key so go ahead and set it
        key1 = SecureRandom.hex

        if key1_old && (key1_old.length == 32)
          key2 = key1_old
          redis.setex "#{@prefix}-key2", timeout, key2
        else
          key2 = nil
        end

        redis.setex "#{@prefix}-key1", timeout, key1
        redis.setex "#{@prefix}-key1_old", timeout * 2, key1

        [key1, key2].compact
      end

      # Process-local counter avoids a Redis round trip on every unprofiled request.
      # Lazily randomizing the initial phase in 0...period keeps the aggregate sampling
      # rate unbiased at 1 / period even for short-lived workers recycled before `period` requests.
      def should_take_snapshot?(period)
        @snapshots_cycle_lock.synchronize do
          @snapshots_cycle = period > 1 ? rand(period) : 0 if @snapshots_cycle.nil?
          @snapshots_cycle += 1
          if @snapshots_cycle % period == 0
            @snapshots_cycle = 0
            true
          else
            false
          end
        end
      end

      PUSH_SNAPSHOT_LUA = <<~LUA
        local group_zset_key = KEYS[1]
        local group_hash_key = KEYS[2]
        local overview_zset_key = KEYS[3]

        local id = ARGV[1]
        local score = tonumber(ARGV[2])
        local group_name = ARGV[3]
        local per_group_limit = tonumber(ARGV[4])
        local groups_limit = tonumber(ARGV[5])
        local prefix = ARGV[6]
        local bytes = ARGV[7]

        local current_group_score = redis.call("ZSCORE", overview_zset_key, group_name)
        if current_group_score == false or score > tonumber(current_group_score) then
          redis.call("ZADD", overview_zset_key, score, group_name)
        end

        local do_save = true
        local overview_size = redis.call("ZCARD", overview_zset_key)
        while (overview_size > groups_limit) do
          local lowest_group = redis.call("ZRANGE", overview_zset_key, 0, 0)[1]
          redis.call("ZREM", overview_zset_key, lowest_group)
          if lowest_group == group_name then
            do_save = false
          else
            local lowest_group_zset_key = prefix .. "-mp-group-snapshot-zset-key-" .. lowest_group
            local lowest_group_hash_key = prefix .. "-mp-group-snapshot-hash-key-" .. lowest_group
            redis.call("DEL", lowest_group_zset_key, lowest_group_hash_key)
          end
          overview_size = overview_size - 1
        end

        if do_save then
          redis.call("ZADD", group_zset_key, score, id)
          local group_size = redis.call("ZCARD", group_zset_key)
          while (group_size > per_group_limit) do
            local lowest_snapshot_id = redis.call("ZRANGE", group_zset_key, 0, 0)[1]
            redis.call("ZREM", group_zset_key, lowest_snapshot_id)
            if lowest_snapshot_id == id then
              do_save = false
            else
              redis.call("HDEL", group_hash_key, lowest_snapshot_id)
            end
            group_size = group_size - 1
          end
          if do_save then
            redis.call("HSET", group_hash_key, id, bytes)
          end
        end
      LUA

      PUSH_SNAPSHOT_LUA_SHA = Digest::SHA1.hexdigest(PUSH_SNAPSHOT_LUA)

      def push_snapshot(page_struct, group_name, config)
        group_zset_key = group_snapshot_zset_key(group_name)
        group_hash_key = group_snapshot_hash_key(group_name)
        overview_zset_key = snapshot_overview_zset_key

        id = page_struct[:id]
        score = page_struct.duration_ms.to_s

        per_group_limit = config.max_snapshots_per_group.to_s
        groups_limit = config.max_snapshot_groups.to_s
        bytes = page_struct.to_storage_json

        cached_redis_eval(
          PUSH_SNAPSHOT_LUA,
          PUSH_SNAPSHOT_LUA_SHA,
          keys: [group_zset_key, group_hash_key, overview_zset_key],
          argv: [id, score, group_name, per_group_limit, groups_limit, @prefix, bytes],
        )
      end

      FETCH_SNAPSHOTS_OVERVIEW_LUA = <<~LUA
        local metadata = {}
        for i, k in ipairs(KEYS) do
          local best = redis.call("ZRANGE", k, 0, 0, "WITHSCORES")[2]
          local count = redis.call("ZCARD", k)
          metadata[i] = {best, count}
        end
        return metadata
      LUA

      FETCH_SNAPSHOTS_OVERVIEW_LUA_SHA = Digest::SHA1.hexdigest(FETCH_SNAPSHOTS_OVERVIEW_LUA)

      def fetch_snapshots_overview
        overview_zset_key = snapshot_overview_zset_key
        groups =
          redis
            .zrange(overview_zset_key, 0, -1, withscores: true)
            .map { |(name, worst_score)| [name, { worst_score: worst_score }] }

        return {} if groups.empty?

        prefixed_group_names = groups.map { |(group_name, _)| group_snapshot_zset_key(group_name) }
        metadata =
          cached_redis_eval(
            FETCH_SNAPSHOTS_OVERVIEW_LUA,
            FETCH_SNAPSHOTS_OVERVIEW_LUA_SHA,
            keys: prefixed_group_names,
          )
        groups.each.with_index do |(_, hash), index|
          best, count = metadata[index]
          hash[:best_score] = best.to_f
          hash[:snapshots_count] = count.to_i
        end
        groups.to_h
      end

      def fetch_snapshots_group(group_name)
        group_hash_key = group_snapshot_hash_key(group_name)
        snapshots = []
        corrupt_snapshots = []
        redis
          .hgetall(group_hash_key)
          .each do |id, bytes|
            page = TimerStruct::Page.from_storage_json(bytes)
            if page
              snapshots << page
            else
              corrupt_snapshots << id
            end
          end
        cleanup_corrupt_snapshots(corrupt_snapshots, group_name) if corrupt_snapshots.size > 0
        snapshots
      end

      def load_snapshot(id, group_name)
        group_hash_key = group_snapshot_hash_key(group_name)
        bytes = redis.hget(group_hash_key, id)
        return if bytes.nil?

        page = TimerStruct::Page.from_storage_json(bytes)
        cleanup_corrupt_snapshots([id], group_name) unless page
        page
      end

      CLEANUP_CORRUPT_SNAPSHOTS_LUA = <<~LUA
        local group_hash_key = KEYS[1]
        local group_zset_key = KEYS[2]
        local overview_zset_key = KEYS[3]
        local group_name = ARGV[1]
        for i = 2, #ARGV do
          local k = ARGV[i]
          redis.call("HDEL", group_hash_key, k)
          redis.call("ZREM", group_zset_key, k)
        end
        if redis.call("ZCARD", group_zset_key) == 0 then
          redis.call("ZREM", overview_zset_key, group_name)
          redis.call("DEL", group_hash_key, group_zset_key)
        else
          local worst_score = tonumber(redis.call("ZRANGE", group_zset_key, -1, -1, "WITHSCORES")[2])
          redis.call("ZADD", overview_zset_key, worst_score, group_name)
        end
      LUA

      CLEANUP_CORRUPT_SNAPSHOTS_LUA_SHA = Digest::SHA1.hexdigest(CLEANUP_CORRUPT_SNAPSHOTS_LUA)

      private

      def user_key(user)
        "#{@prefix}-#{user}-v2"
      end

      def set_unviewed_without_lua(user, id)
        key = user_key(user)
        ttl = redis.ttl(prefixed_id(id))
        now = wall_time
        redis.pipelined do |pipe|
          if ttl >= 0
            pipe.zadd(key, now + ttl, id)
          elsif ttl == -1
            pipe.zadd(key, now + @expires_in_seconds, id)
          end
          pipe.expire(key, @expires_in_seconds)
        end
      end

      def set_all_unviewed_without_lua(user, ids)
        key = user_key(user)
        ttls = redis.pipelined { |pipe| ids.each { |id| pipe.ttl(prefixed_id(id)) } }
        now = wall_time
        redis.pipelined do |pipe|
          pipe.del(key)
          ids.each_with_index do |id, i|
            ttl = ttls[i]
            if ttl >= 0
              pipe.zadd(key, now + ttl, id)
            elsif ttl == -1
              pipe.zadd(key, now + @expires_in_seconds, id)
            end
          end
          pipe.expire(key, @expires_in_seconds)
        end
      end

      def prefixed_id(id)
        # Metadata keys all start with a dash after the store prefix.
        "#{@prefix}:page:#{id}"
      end

      def flamegraphs_key(user)
        "#{@prefix}-flamegraphs-#{Digest::SHA256.hexdigest(user)}"
      end

      def redis
        @redis_connection ||=
          begin
            require "redis" unless defined?(Redis)
            Redis.new(@args)
          end
      end

      def group_snapshot_zset_key(group_name)
        # if you change this key, remember to change it in the LUA script in
        # the push_snapshot method as well
        "#{@prefix}-mp-group-snapshot-zset-key-#{group_name}"
      end

      def group_snapshot_hash_key(group_name)
        # if you change this key, remember to change it in the LUA script in
        # the push_snapshot method as well
        "#{@prefix}-mp-group-snapshot-hash-key-#{group_name}"
      end

      def snapshot_overview_zset_key
        "#{@prefix}-mp-overviewgroup-snapshot-zset-key"
      end

      def cached_redis_eval(script, script_sha, reraise: true, argv: [], keys: [])
        begin
          redis.evalsha(script_sha, argv: argv, keys: keys)
        rescue ::Redis::CommandError => e
          if e.message.start_with?("NOSCRIPT")
            redis.eval(script, argv: argv, keys: keys)
          else
            raise e if reraise
          end
        end
      end

      def cleanup_corrupt_snapshots(corrupt_snapshots_ids, group_name)
        group_hash_key = group_snapshot_hash_key(group_name)
        group_zset_key = group_snapshot_zset_key(group_name)
        overview_zset_key = snapshot_overview_zset_key
        cached_redis_eval(
          CLEANUP_CORRUPT_SNAPSHOTS_LUA,
          CLEANUP_CORRUPT_SNAPSHOTS_LUA_SHA,
          keys: [group_hash_key, group_zset_key, overview_zset_key],
          argv: [group_name, *corrupt_snapshots_ids],
        )
      end

      # only used in tests
      def wipe_snapshots_data
        @snapshots_cycle_lock.synchronize { @snapshots_cycle = 0 }
        keys = redis.keys(group_snapshot_hash_key("*"))
        keys += redis.keys(group_snapshot_zset_key("*"))
        redis.del(keys, snapshot_overview_zset_key)
      end
    end
  end
end
