# frozen_string_literal: true

require "tmpdir"

describe "Storage performance invariants" do
  describe Rack::MiniProfiler::FileStore do
    around do |example|
      Dir.mktmpdir do |dir|
        @tmp_dir = dir
        example.run
      end
    end

    let(:store) { described_class.new(path: File.join(@tmp_dir, "cache")) }

    def store_page(id)
      page = Rack::MiniProfiler::TimerStruct::Page.new({})
      page[:id] = id
      store.save(page)
    end

    it "reuses memoized path digests across unviewed reads and writes" do
      ids = Array.new(20) { |i| format("page-%02d", i) }
      ids.each { |id| store_page(id) }
      store_page("page-fresh")
      store.set_all_unviewed("alice", ids)

      # All 20 page IDs, page-fresh, and user key were already hashed above;
      # subsequent operations should not re-hash them.
      expect(Digest::SHA256).not_to receive(:hexdigest)

      store.set_unviewed("alice", "page-fresh")
      expect(store.get_unviewed_ids("alice")).to eq(ids + ["page-fresh"])

      store.set_viewed("alice", "page-fresh")
      expect(store.get_unviewed_ids("alice")).to eq(ids)
    end
  end
end
