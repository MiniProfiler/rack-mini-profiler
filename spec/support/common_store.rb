# frozen_string_literal: true

RSpec.shared_examples "snapshots storage" do |store|
  before { store.send(:wipe_snapshots_data) }

  describe "#should_take_snapshot?" do
    it "returns true once every N calls" do
      store.send(:wipe_snapshots_data)

      expect(store.should_take_snapshot?(3)).to eq(false)
      expect(store.should_take_snapshot?(3)).to eq(false)
      expect(store.should_take_snapshot?(3)).to eq(true)

      expect(store.should_take_snapshot?(3)).to eq(false)
      expect(store.should_take_snapshot?(3)).to eq(false)
      expect(store.should_take_snapshot?(3)).to eq(true)

      expect(store.should_take_snapshot?(3)).to eq(false)

      store.send(:wipe_snapshots_data)

      expect(store.should_take_snapshot?(5)).to eq(false)
      expect(store.should_take_snapshot?(5)).to eq(false)
      expect(store.should_take_snapshot?(5)).to eq(false)
      expect(store.should_take_snapshot?(5)).to eq(false)
      expect(store.should_take_snapshot?(5)).to eq(true)

      expect(store.should_take_snapshot?(5)).to eq(false)
      expect(store.should_take_snapshot?(5)).to eq(false)
      expect(store.should_take_snapshot?(5)).to eq(false)
      expect(store.should_take_snapshot?(5)).to eq(false)
      expect(store.should_take_snapshot?(5)).to eq(true)

      expect(store.should_take_snapshot?(5)).to eq(false)
    end
  end

  describe "#push_snapshot" do
    it "updates the score of the group in the overview set" do
      pstruct1 = page_class.new({}).tap { |s| s[:root].record_time(10.0) }
      store.push_snapshot(pstruct1, "group1", config)
      overview = store.snapshots_overview
      expect(overview.size).to eq(1)
      expect(overview.first[:worst_score]).to eq(10.0)

      pstruct2 = page_class.new({}).tap { |s| s[:root].record_time(20.0) }
      store.push_snapshot(pstruct2, "group1", config)
      overview = store.snapshots_overview
      expect(overview.size).to eq(1)
      expect(overview.first[:worst_score]).to eq(20.0)

      pstruct3 = page_class.new({}).tap { |s| s[:root].record_time(5.0) }
      store.push_snapshot(pstruct3, "group1", config)
      overview = store.snapshots_overview
      expect(overview.size).to eq(1)
      expect(overview.first[:worst_score]).to eq(20.0)
    end

    it "deletes the group of the best perf when the groups limit is exceeded" do
      config.max_snapshot_groups = 2
      pstruct1 = page_class.new({}).tap { |s| s[:root].record_time(10.0) }
      store.push_snapshot(pstruct1, "group1", config)

      pstruct2 = page_class.new({}).tap { |s| s[:root].record_time(20.0) }
      store.push_snapshot(pstruct2, "group2", config)

      worst_scores = store.snapshots_overview.map { |group| group[:worst_score] }
      expect(worst_scores.size).to eq(2)
      expect(worst_scores).to contain_exactly(20.0, 10.0)
      expect(store.snapshots_group("group1").size).to be > 0
      expect(store.snapshots_group("group2").size).to be > 0

      pstruct3 = page_class.new({}).tap { |s| s[:root].record_time(30.0) }
      store.push_snapshot(pstruct3, "group3", config)

      worst_scores = store.snapshots_overview.map { |group| group[:worst_score] }
      expect(worst_scores.size).to eq(2)
      expect(worst_scores).to contain_exactly(30.0, 20.0)
      expect(store.snapshots_group("group1").size).to be == 0
      expect(store.snapshots_group("group2").size).to be > 0
      expect(store.snapshots_group("group3").size).to be > 0

      pstruct4 = page_class.new({}).tap { |s| s[:root].record_time(5.0) }
      store.push_snapshot(pstruct4, "group4", config)

      worst_scores = store.snapshots_overview.map { |group| group[:worst_score] }
      expect(worst_scores.size).to eq(2)
      expect(worst_scores).to contain_exactly(30.0, 20.0)
      expect(store.snapshots_group("group1").size).to be == 0
      expect(store.snapshots_group("group2").size).to be > 0
      expect(store.snapshots_group("group3").size).to be > 0
      expect(store.snapshots_group("group4").size).to be == 0
    end

    it "deletes as many snapshot groups as needed to stay within the configured limit" do
      config.max_snapshot_groups = 3
      pstruct1 = page_class.new({}).tap { |s| s[:root].record_time(10.0) }
      store.push_snapshot(pstruct1, "group1", config)

      pstruct2 = page_class.new({}).tap { |s| s[:root].record_time(20.0) }
      store.push_snapshot(pstruct2, "group2", config)

      pstruct3 = page_class.new({}).tap { |s| s[:root].record_time(30.0) }
      store.push_snapshot(pstruct3, "group3", config)

      expect(store.snapshots_overview.size).to eq(3)

      config.max_snapshot_groups = 1

      pstruct4 = page_class.new({}).tap { |s| s[:root].record_time(40.0) }
      store.push_snapshot(pstruct4, "group4", config)

      worst_scores = store.snapshots_overview.map { |group| group[:worst_score] }
      expect(worst_scores).to contain_exactly(40.0)
      expect(store.snapshots_group("group1").size).to be == 0
      expect(store.snapshots_group("group2").size).to be == 0
      expect(store.snapshots_group("group3").size).to be == 0
      expect(store.snapshots_group("group4").size).to be == 1

      store.send(:wipe_snapshots_data)

      config.max_snapshot_groups = 3
      pstruct1 = page_class.new({}).tap { |s| s[:root].record_time(10.0) }
      store.push_snapshot(pstruct1, "group1", config)

      pstruct2 = page_class.new({}).tap { |s| s[:root].record_time(20.0) }
      store.push_snapshot(pstruct2, "group2", config)

      pstruct3 = page_class.new({}).tap { |s| s[:root].record_time(30.0) }
      store.push_snapshot(pstruct3, "group3", config)

      expect(store.snapshots_overview.size).to eq(3)

      config.max_snapshot_groups = 1

      pstruct4 = page_class.new({}).tap { |s| s[:root].record_time(5.0) }
      store.push_snapshot(pstruct4, "group4", config)

      worst_scores = store.snapshots_overview.map { |group| group[:worst_score] }
      expect(worst_scores).to contain_exactly(30.0)
      expect(store.snapshots_group("group1").size).to be == 0
      expect(store.snapshots_group("group2").size).to be == 0
      expect(store.snapshots_group("group3").size).to be == 1
      expect(store.snapshots_group("group4").size).to be == 0
    end

    it "deletes the snapshot of the best perf in the group when the per-group limit is exceeded" do
      config.max_snapshots_per_group = 2
      pstruct1 = page_class.new({}).tap { |s| s[:root].record_time(10.0) }
      store.push_snapshot(pstruct1, "group1", config)

      pstruct2 = page_class.new({}).tap { |s| s[:root].record_time(20.0) }
      store.push_snapshot(pstruct2, "group1", config)

      durations = store.snapshots_group("group1").map { |s| s[:duration] }
      expect(durations).to contain_exactly(20.0, 10.0)

      pstruct3 = page_class.new({}).tap { |s| s[:root].record_time(30.0) }
      store.push_snapshot(pstruct3, "group1", config)

      durations = store.snapshots_group("group1").map { |s| s[:duration] }
      expect(durations).to contain_exactly(30.0, 20.0)

      pstruct4 = page_class.new({}).tap { |s| s[:root].record_time(5.0) }
      store.push_snapshot(pstruct4, "group1", config)

      durations = store.snapshots_group("group1").map { |s| s[:duration] }
      expect(durations).to contain_exactly(30.0, 20.0)
    end

    it "deletes as many snapshot in the group as needed to stay within the configured limit per group" do
      config.max_snapshots_per_group = 3
      pstruct1 = page_class.new({}).tap { |s| s[:root].record_time(10.0) }
      store.push_snapshot(pstruct1, "group1", config)

      pstruct2 = page_class.new({}).tap { |s| s[:root].record_time(20.0) }
      store.push_snapshot(pstruct2, "group1", config)

      pstruct3 = page_class.new({}).tap { |s| s[:root].record_time(30.0) }
      store.push_snapshot(pstruct3, "group1", config)

      expect(store.snapshots_group("group1").size).to eq(3)

      config.max_snapshots_per_group = 1

      pstruct4 = page_class.new({}).tap { |s| s[:root].record_time(40.0) }
      store.push_snapshot(pstruct4, "group1", config)

      durations = store.snapshots_group("group1").map { |s| s[:duration] }
      expect(durations).to contain_exactly(40.0)

      store.send(:wipe_snapshots_data)

      config.max_snapshots_per_group = 3
      pstruct1 = page_class.new({}).tap { |s| s[:root].record_time(10.0) }
      store.push_snapshot(pstruct1, "group1", config)

      pstruct2 = page_class.new({}).tap { |s| s[:root].record_time(20.0) }
      store.push_snapshot(pstruct2, "group1", config)

      pstruct3 = page_class.new({}).tap { |s| s[:root].record_time(30.0) }
      store.push_snapshot(pstruct3, "group1", config)

      expect(store.snapshots_group("group1").size).to eq(3)

      config.max_snapshots_per_group = 1

      pstruct4 = page_class.new({}).tap { |s| s[:root].record_time(5.0) }
      store.push_snapshot(pstruct4, "group1", config)

      durations = store.snapshots_group("group1").map { |s| s[:duration] }
      expect(durations).to contain_exactly(30.0)
    end
  end

  describe "#fetch_snapshots_group" do
    it "returns all snapshots of the requested group" do
      page1 = page_class.new({}).tap { |s| s[:root].record_time(1.0) }
      store.push_snapshot(page1, "group1", config)

      snapshots = store.fetch_snapshots_group("group1")
      expect(snapshots.map { |s| s[:id] }).to contain_exactly(page1[:id])

      page2 = page_class.new({}).tap { |s| s[:root].record_time(2.0) }
      store.push_snapshot(page2, "group1", config)

      snapshots = store.fetch_snapshots_group("group1")
      expect(snapshots.map { |s| s[:id] }).to contain_exactly(page1[:id], page2[:id])

      page3 = page_class.new({}).tap { |s| s[:root].record_time(2.0) }
      store.push_snapshot(page3, "group2", config)

      snapshots = store.fetch_snapshots_group("group1")
      expect(snapshots.map { |s| s[:id] }).to contain_exactly(page1[:id], page2[:id])
      snapshots = store.fetch_snapshots_group("group2")
      expect(snapshots.map { |s| s[:id] }).to contain_exactly(page3[:id])
    end
  end

  describe "#load_snapshot" do
    it "finds snapshot by id" do
      store.send(:wipe_snapshots_data)

      page = Rack::MiniProfiler::TimerStruct::Page.new({})
      page[:root].record_time(400)
      store.push_snapshot(page, "group1", Rack::MiniProfiler::Config.default)

      loaded = store.load_snapshot(page[:id], "group1")
      expect(loaded).to be_instance_of(Rack::MiniProfiler::TimerStruct::Page)
      expect(loaded[:id]).to eq(page[:id])
    end

    it "returns nil for non-existent snapshots" do
      store.send(:wipe_snapshots_data)

      page = Rack::MiniProfiler::TimerStruct::Page.new({})
      page[:root].record_time(400)
      store.push_snapshot(page, "group1", Rack::MiniProfiler::Config.default)

      loaded = store.load_snapshot("idontexist", "group1")
      expect(loaded).to eq(nil)
    end

    it "returns nil for non-existent snapshot group" do
      store.send(:wipe_snapshots_data)

      page = Rack::MiniProfiler::TimerStruct::Page.new({})
      page[:root].record_time(400)
      store.push_snapshot(page, "group1", Rack::MiniProfiler::Config.default)

      loaded = store.load_snapshot(page[:id], "groupdoesnotexist")
      expect(loaded).to eq(nil)
    end
  end
end

RSpec.shared_examples "flamegraph history" do
  let(:graph) do
    Rack::MiniProfiler::TimerStruct::Page
      .new("REQUEST_METHOD" => "POST", "PATH_INFO" => "/orders", "QUERY_STRING" => "token=secret")
      .tap do |page|
        page[:user] = "alice"
        page[:has_flamegraph] = true
        page[:flamegraph] = { samples: 1 }
        page.root.record_time(12.5)
      end
  end

  it "does not turn invalid user data into a different identity when re-saving" do
    graph[:user] = "\xFF".b
    store.save(graph)
    store.save(store.load(graph[:id]))
    expect(store.flamegraphs("\uFFFD")).to be_empty
  end

  it "keeps non-UTF-8 paths and missing durations consistent across re-saves" do
    graph[:request_path] = "/caf\xE9".dup.force_encoding("ISO-8859-1")
    graph.root[:duration_milliseconds] = nil
    store.save(graph)
    store.save(store.load(graph[:id]))
    expect(store.flamegraphs("alice")).to match([include(path: "/café", duration: 0)])
  end

  it "lists only metadata for the owner and never duplicates a re-saved graph" do
    store.save(graph)
    store.save(store.load(graph[:id]))
    ordinary = Rack::MiniProfiler::TimerStruct::Page.new({})
    ordinary[:user] = "alice"
    store.save(ordinary)
    expect(store).not_to receive(:load)
    expect(store.flamegraphs("bob")).to be_empty
    expect(store.flamegraphs("alice")).to eq(
      [
        {
          id: graph[:id],
          path: "/orders",
          method: "POST",
          started_at: graph[:started_at],
          duration: 12.5,
        },
      ],
    )
  end
end
