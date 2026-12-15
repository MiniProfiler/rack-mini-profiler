# frozen_string_literal: true

describe Rack::MiniProfiler::MemoryStore do
  let(:config) { Rack::MiniProfiler::Config.default }
  let(:page_class) { Rack::MiniProfiler::TimerStruct::Page }

  it_behaves_like "flamegraph history" do
    let(:store) { described_class.new(expires_in: 1) }

    it "drops expired flamegraphs during cleanup" do
      graph[:started] -= 2000
      store.save(graph)
      store.cleanup_cache
      expect(store.flamegraphs("alice")).to be_empty
    end
  end

  include_examples "snapshots storage", Rack::MiniProfiler::MemoryStore.new

  context "page struct" do
    before { @store = Rack::MiniProfiler::MemoryStore.new }

    describe "storage" do
      it "can store a PageStruct and retrieve it" do
        page_struct = { id: "XYZ", random: "random" }
        @store.save(page_struct)
        page_struct = @store.load("XYZ")
        expect(page_struct[:id]).to eq("XYZ")
        expect(page_struct[:random]).to eq("random")
      end

      it "can list unviewed items for a user" do
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        expect(@store.get_unviewed_ids("a")).to eq(%w[XYZ ABC])
      end

      it "can set all unviewed items for a user" do
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        @store.set_all_unviewed("a", %w[111 222])
        expect(@store.get_unviewed_ids("a")).to eq(%w[111 222])
        @store.set_all_unviewed("a", [])
      end

      it "can set an item to viewed once it is unviewed" do
        @store.set_unviewed("a", "XYZ")
        @store.set_unviewed("a", "ABC")
        @store.set_viewed("a", "XYZ")
        expect(@store.get_unviewed_ids("a")).to eq(["ABC"])
      end
    end
  end

  describe "cleanup_cache" do
    before { @fast_expiring_store = Rack::MiniProfiler::MemoryStore.new(expires_in: 1) }

    it "cleans up expired values" do
      old_page_struct = {
        id: "XYZ",
        random: "random",
        started: ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - 2) * 1000).to_i,
      }
      @fast_expiring_store.save(old_page_struct)
      old_page_struct = @fast_expiring_store.load("XYZ")
      expect(old_page_struct[:id]).to eq("XYZ")
      @fast_expiring_store.cleanup_cache
      page_struct = @fast_expiring_store.load("XYZ")
      expect(page_struct).to eq(nil)
    end

    it "removes expired IDs from all queues without reordering fresh timings" do
      store = @fast_expiring_store
      store.save(id: "old", started: 1000)
      store.save(id: "one", started: 2500)
      store.save(id: "two", started: 2600)
      store.set_all_unviewed("alice", %w[two old one].freeze)
      store.set_unviewed("bob", "old")

      clock_travel(3) { store.cleanup_cache }
      expect(store.get_unviewed_ids("alice")).to eq(%w[two one])
      expect(store.get_unviewed_ids("bob")).to be_empty
    end
  end

  describe "allowed_tokens" do
    before { @store = Rack::MiniProfiler::MemoryStore.new }

    it "returns tokens" do
      tokens = @store.allowed_tokens
      expect(tokens.length).to eq(1)
      expect(tokens).to eq(@store.allowed_tokens)

      clock_travel(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1) do
        new_tokens = @store.allowed_tokens
        expect(new_tokens.length).to eq(1)
        expect(new_tokens).to eq(tokens)
      end

      clock_travel(
        Process.clock_gettime(Process::CLOCK_MONOTONIC) +
          Rack::MiniProfiler::AbstractStore::MAX_TOKEN_AGE + 1,
      ) do
        new_tokens = @store.allowed_tokens
        expect(new_tokens.length).to eq(2)
        expect((new_tokens - tokens).length).to eq(1)
      end
    end
  end
end
