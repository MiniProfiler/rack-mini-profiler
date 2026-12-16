# frozen_string_literal: true

describe Rack::MiniProfiler::FileStore do
  context "page struct" do
    before do
      @tmp_path = Dir.mktmpdir
      @path = File.join(@tmp_path, "cache")
      @store = Rack::MiniProfiler::FileStore.new(path: @path)
    end

    after { FileUtils.remove_entry(@tmp_path) }

    it_behaves_like "flamegraph history" do
      let(:store) { @store }

      it "keeps the saved graph available if the metadata write fails" do
        allow(store).to receive(:flamegraph_prefix).and_raise(Errno::EACCES)
        expect(Rack::MiniProfiler.config.storage_failure).to receive(:call).with(
          an_instance_of(Errno::EACCES),
        )
        store.save(graph)
        expect(store.load(graph[:id])[:flamegraph]).not_to be_nil
      end

      it "lists across instances and drops entries when the page disappears" do
        store.save(graph)
        reader = described_class.new(path: @path)
        expect(reader.flamegraphs("alice").first[:id]).to eq(graph[:id])
        File.delete(Dir[File.join(@path, "mp_timers_*")].first)
        expect(reader.flamegraphs("alice")).to be_empty
      end
    end

    describe "allowed_tokens" do
      it "returns tokens" do
        base_time = 1_700_000_000.0
        allow(@store).to receive(:wall_time).and_return(base_time)

        @store.flush_tokens

        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(1)
        expect(tokens).to eq(@store.allowed_tokens)

        allow(@store).to receive(:wall_time).and_return(base_time + 1)
        new_tokens = @store.allowed_tokens
        expect(new_tokens.length).to eq(1)
        expect(new_tokens).to eq(tokens)

        # Minor backward clock skew within slack does not force a rotation
        allow(@store).to receive(:wall_time).and_return(base_time - 60)
        expect(@store.allowed_tokens).to eq(tokens)

        allow(@store).to receive(:wall_time).and_return(
          base_time + Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE + 1,
        )
        new_tokens = @store.allowed_tokens
        expect(new_tokens.length).to eq(2)
        expect((new_tokens - tokens).length).to eq(1)
      end

      it "does not depend on CLOCK_MONOTONIC across reboots or hosts" do
        base_time = 1_700_000_000.0
        allow(@store).to receive(:wall_time).and_return(base_time)

        @store.flush_tokens
        tokens = nil
        clock_travel(100_000.0) { tokens = @store.allowed_tokens }

        # Simulate a reboot resetting CLOCK_MONOTONIC near zero
        rotated = nil
        clock_travel(1.0) do
          expect(@store.allowed_tokens).to eq(tokens)
          allow(@store).to receive(:wall_time).and_return(
            base_time + Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE + 1,
          )
          rotated = @store.allowed_tokens
          expect(rotated.length).to eq(2)
          expect(rotated).to include(tokens.first)
        end

        # Simulate another host with much higher monotonic uptime
        clock_travel(100_000_000.0) { expect(@store.allowed_tokens).to eq(rotated) }
      end

      it "smoothly rotates legacy monotonic, far-future, or malformed token records" do
        base_time = 1_700_000_000.0
        allow(@store).to receive(:wall_time).and_return(base_time)

        cache = @store.instance_variable_get(:@auth_token_cache)

        legacy_token = SecureRandom.hex
        cache[""] = [legacy_token, nil, 500_000.0]
        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(2)
        expect(tokens[1]).to eq(legacy_token)

        far_future_token = SecureRandom.hex
        cache[""] = [
          far_future_token,
          nil,
          base_time + Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE * 10,
        ]
        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(2)
        expect(tokens[1]).to eq(far_future_token)

        [nil, "invalid", {}, []].each do |bad_cycle_at|
          token = SecureRandom.hex
          cache[""] = [token, nil, bad_cycle_at]
          tokens = @store.allowed_tokens
          expect(tokens.length).to eq(2)
          expect(tokens[1]).to eq(token)
        end

        # Non-array payload (even a 32-char string) must not be promoted to token2
        stray_string = SecureRandom.hex
        cache[""] = stray_string
        tokens = @store.allowed_tokens
        expect(tokens.length).to eq(1)
        expect(tokens).not_to include(stray_string)

        token_file = Dir.glob(File.join(@path, "tokens_*")).first
        File.write(token_file, "{")
        expect(@store.allowed_tokens.size).to eq(1)
        expect(JSON.parse(File.read(token_file))).to be_an(Array)
      end

      it "deletes the cached token record when flushed" do
        @store.allowed_tokens
        expect(Dir.children(@path)).to include(a_string_starting_with("tokens_"))
        @store.flush_tokens
        expect(Dir.children(@path)).to be_empty
        expect(@store.flush_tokens).to be_nil
      end

      it "does not rewrite the token file when tokens have not cycled" do
        base_time = 1_700_000_000.0
        allow(@store).to receive(:wall_time).and_return(base_time)

        @store.flush_tokens
        tokens = @store.allowed_tokens

        cache = @store.instance_variable_get(:@auth_token_cache)
        expect(cache).not_to receive(:[]=)
        expect(@store.allowed_tokens).to eq(tokens)
      end
    end

    describe "cleanup_cache" do
      it "removes expired orphan temp files but leaves recent writes alone" do
        expired = File.join(@path, ".mp_cache-expired")
        fresh = File.join(@path, ".mp_cache-fresh")
        File.write(expired, "")
        File.write(fresh, "")
        past = Time.now - described_class::EXPIRES_IN_SECONDS - 1
        File.utime(past, past, expired)

        @store.cleanup_cache
        expect(File).not_to exist(expired)
        expect(File).to exist(fresh)
      end

      it "continues cleaning after another process removes a file" do
        missing = File.join(@path, ".mp_cache-missing")
        expired = File.join(@path, ".mp_cache-expired")
        File.write(expired, "")
        past = Time.now - described_class::EXPIRES_IN_SECONDS - 1
        File.utime(past, past, expired)
        allow(Dir).to receive(:children).and_call_original
        allow(Dir).to receive(:children).with(@path).and_return(
          [File.basename(missing), File.basename(expired)],
        )

        @store.cleanup_cache
        expect(File).not_to exist(expired)
      end
    end

    describe "storage" do
      it "can store a PageStruct and retrieve it" do
        page_struct = Rack::MiniProfiler::TimerStruct::Page.new({})
        page_struct[:random] = "random"
        page_struct[:custom_fields] = { "field" => "value" }
        page_struct[:flamegraph] = { "samples" => 3 }
        @store.save(page_struct)

        loaded = @store.load(page_struct[:id])
        expect(loaded[:random]).to eq("random")
        expect(loaded[:id]).to eq(page_struct[:id])
        expect(loaded[:custom_fields]).to eq(page_struct[:custom_fields])
        expect(loaded[:flamegraph]).to eq(page_struct[:flamegraph])
        expect(JSON.parse(File.read(Dir.glob(File.join(@path, "mp_timers_*")).first))).to include(
          "id" => page_struct[:id],
        )
      end

      it "treats a corrupt JSON page file as a cache miss" do
        page = Rack::MiniProfiler::TimerStruct::Page.new({})
        @store.save(page)
        timer_file = Dir.glob(File.join(@path, "mp_timers_*")).first
        File.write(timer_file, "{")
        expect(@store.load(page[:id])).to be_nil
      end

      it "keeps the existing file and cleans up the temporary file when rename fails" do
        page = Rack::MiniProfiler::TimerStruct::Page.new({})
        @store.save(page)
        files = Dir.children(@path)
        page[:has_user_viewed] = true

        allow(File).to receive(:rename).and_raise(Errno::EACCES)
        expect { @store.save(page) }.to raise_error(Errno::EACCES)
        expect(Dir.children(@path)).to eq(files)
        expect(@store.load(page[:id])[:has_user_viewed]).to eq(false)
      end

      it "keeps untrusted page IDs and users inside the cache directory" do
        Dir.mkdir(File.join(@path, "mp_timers_subdir"))
        Dir.mkdir(File.join(@path, "mp_views_subdir"))
        id = "subdir/../../outside-timer"
        user = "subdir/../../outside-views"
        page = Rack::MiniProfiler::TimerStruct::Page.new({})
        page[:id] = id
        @store.save(page)
        @store.set_unviewed(user, id)

        expect(File.exist?(File.join(@tmp_path, "outside-timer"))).to eq(false)
        expect(File.exist?(File.join(@tmp_path, "outside-views"))).to eq(false)
        expect(Dir.children(@path)).to include(a_string_matching(/\Amp_timers_[0-9a-f]{64}\z/))
        expect(Dir.children(@path)).to include(a_string_matching(/\Amp_views_[0-9a-f]{64}\z/))
        expect(@store.load(id)[:id]).to eq(id)
        expect(@store.get_unviewed_ids(user)).to eq([id])
      end

      def store_page(id)
        page = Rack::MiniProfiler::TimerStruct::Page.new({})
        page[:id] = id
        @store.save(page)
      end

      it "can list unviewed items for a user" do
        store_page("XYZ")
        store_page("ABC")
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        expect(@store.get_unviewed_ids("a").sort.to_a).to eq(%w[XYZ ABC].sort.to_a)
      end

      it "filters non-string elements when reading or updating saved unviewed IDs" do
        store_page("XYZ")
        store_page("ABC")
        cache = @store.instance_variable_get(:@user_view_cache)
        cache["a"] = ["XYZ", nil, 42, {}]
        expect(@store.get_unviewed_ids("a")).to eq(["XYZ"])

        @store.set_unviewed("a", "ABC")
        expect(cache["a"]).to eq(%w[XYZ ABC])

        cache["a"] = ["XYZ", "ABC", []]
        @store.set_viewed("a", "XYZ")
        expect(cache["a"]).to eq(["ABC"])
      end

      it "can set all unviewed items for a user" do
        %w[XYZ ABC 111 222].each { |id| store_page(id) }
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        @store.set_all_unviewed("a", %w[111 222])
        expect(@store.get_unviewed_ids("a")).to eq(%w[111 222])
        @store.set_all_unviewed("a", [])
      end

      it "can set an item to viewed once it is unviewed" do
        store_page("XYZ")
        store_page("ABC")
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        @store.set_viewed("a", "XYZ")
        expect(@store.get_unviewed_ids("a")).to eq(["ABC"])
      end

      it "omits expired timings even when the unviewed list is still fresh" do
        store_page("old")
        @store.set_unviewed("alice", "old")
        past = Time.now - described_class::EXPIRES_IN_SECONDS - 1
        File.utime(past, past, Dir.glob(File.join(@path, "mp_timers_*")).first)
        store_page("fresh")
        @store.set_unviewed("alice", "fresh")

        @store.cleanup_cache
        expect(@store.get_unviewed_ids("alice")).to eq(["fresh"])
      end

      it "serializes and deserializes JSON outside @timer_struct_lock" do
        lock = @store.instance_variable_get(:@timer_struct_lock)
        page = Rack::MiniProfiler::TimerStruct::Page.new({})
        save_locked = nil
        allow(page).to receive(:to_storage_json).and_wrap_original do |method, *args|
          save_locked = lock.owned?
          method.call(*args)
        end

        @store.save(page)
        expect(save_locked).to be(false)

        load_locked = nil
        allow(Rack::MiniProfiler::TimerStruct::Page).to receive(
          :from_storage_json,
        ).and_wrap_original do |method, *args|
          load_locked = lock.owned?
          method.call(*args)
        end

        expect(@store.load(page[:id])[:id]).to eq(page[:id])
        expect(load_locked).to be(false)
      end

      it "returns nil on cache miss without calling from_storage_json" do
        expect(Rack::MiniProfiler::TimerStruct::Page).not_to receive(:from_storage_json)
        expect(@store.load("does-not-exist")).to be_nil
      end

      it "reflects updates written by another FileStore instance on the same directory" do
        other = described_class.new(path: @path)
        store_page("P1")
        @store.set_unviewed("alice", "P1")
        expect(other.get_unviewed_ids("alice")).to eq(["P1"])

        page2 = Rack::MiniProfiler::TimerStruct::Page.new({})
        page2[:id] = "P2"
        other.save(page2)
        other.set_unviewed("alice", "P2")
        expect(@store.get_unviewed_ids("alice")).to eq(%w[P1 P2])

        other.set_viewed("alice", "P1")
        expect(@store.get_unviewed_ids("alice")).to eq(["P2"])

        tokens = @store.allowed_tokens
        other.flush_tokens
        expect(@store.allowed_tokens).not_to eq(tokens)
      end

      it "prunes expired ids from the persisted views file across multiple expiry cycles" do
        cache = @store.instance_variable_get(:@user_view_cache)
        past = Time.now - described_class::EXPIRES_IN_SECONDS - 1

        5.times do |cycle|
          # Expire all timer files from previous cycles while keeping the views file fresh.
          Dir.glob(File.join(@path, "mp_timers_*")).each { |f| File.utime(past, past, f) }
          @store.cleanup_cache

          live_id = "cycle-#{cycle}"
          store_page(live_id)
          @store.set_unviewed("alice", live_id)

          expect(cache["alice"]).to eq([live_id])
          expect(@store.get_unviewed_ids("alice")).to eq([live_id])
        end

        # set_viewed also persists pruning of expired ids even when the target id is absent.
        Dir.glob(File.join(@path, "mp_timers_*")).each { |f| File.utime(past, past, f) }
        @store.cleanup_cache
        store_page("still-live")
        cache["alice"] = %w[cycle-4 still-live]

        @store.set_viewed("alice", "not-present")
        expect(cache["alice"]).to eq(["still-live"])
      end

      it "does not rewrite the views file when set_viewed is called for an absent id" do
        store_page("XYZ")
        @store.set_unviewed("a", "XYZ")
        cache = @store.instance_variable_get(:@user_view_cache)

        expect(cache).not_to receive(:[]=)
        @store.set_viewed("a", "NOT_PRESENT")
        @store.set_viewed("no-such-user", "XYZ")
      end

      it "bounds FileCache path memoization and skips caching oversized keys" do
        cache = Rack::MiniProfiler::FileStore::FileCache.new(@path, "bounded")
        limit = Rack::MiniProfiler::FileStore::FileCache::MAX_PATH_CACHE_SIZE

        (limit + 25).times { |i| cache.exist?("key-#{i}") }
        path_cache = cache.instance_variable_get(:@path_cache)
        expect(path_cache.size).to eq(limit)

        huge_key = "x" * (Rack::MiniProfiler::FileStore::FileCache::MAX_CACHED_KEY_BYTES + 1)
        cache.exist?(huge_key)
        expect(path_cache.key?(huge_key)).to be(false)
      end
    end
  end
end
