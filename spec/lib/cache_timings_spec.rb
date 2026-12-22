# frozen_string_literal: true

require "active_support"
require "active_support/cache"
require "rails"
require "mini_profiler_rails/railtie"
require "mini_profiler/agent/report"

RSpec.describe Rack::MiniProfiler::CacheTimings do
  let(:profiler) { Rack::MiniProfiler }
  let(:page) { profiler.current.page_struct }
  let(:type) { described_class::TYPE }
  let(:stats) { page[:custom_timing_stats][type] }
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }

  # Subscribe through the railtie helper, as Rails apps do. Other specs may have
  # booted the railtie, so start without its subscriptions.
  around do |example|
    notifier = ActiveSupport::Notifications.notifier
    ActiveSupport::Notifications.notifier = ActiveSupport::Notifications::Fanout.new
    described_class::EVENTS.each do |event|
      Rack::MiniProfilerRails.subscribe(event) do |_, start, finish, _, payload|
        described_class.record((finish - start) * 1000, payload)
      end
    end
    example.run
  ensure
    ActiveSupport::Notifications.notifier = notifier
  end

  before { profiler.create_current }
  after { profiler.current = nil }

  it "counts a fetch miss as a read and a write, without the block's time" do
    cache.fetch("a") { sleep 0.03 }
    expect(stats).to include(count: 2, hits: 0, misses: 1)
    expect(stats[:duration]).to be < 20

    cache.fetch("a") { raise "cached" }
    expect(stats).to include(count: 3, hits: 1, misses: 1)
  end

  it "counts every key of a multi read, but one call" do
    cache.write_multi({ "a" => 1, "b" => 2 })
    cache.read_multi("a", "b", "c")
    expect(stats).to include(count: 2, hits: 2, misses: 1)
  end

  it "leaves out a fetch_multi duration that includes the app's block" do
    cache.fetch_multi("a", "b") { sleep 0.02 }
    expect(stats).to include(count: 2, hits: 0, misses: 2)
    expect(stats[:duration]).to be < 20

    cache.fetch_multi("a", "b") { raise "cached" }
    expect(page.root[:custom_timings][type].last).to include_attributes(hits: 2, misses: 0)
    expect(page.root[:custom_timings][type].last[:duration_milliseconds]).to be > 0
  end

  it "counts writes and deletes without hits or misses" do
    cache.write("a", 1)
    cache.exist?("a")
    cache.delete("a")
    expect(stats[:count]).to eq(3)
    expect(stats).not_to include(:hits, :misses)
  end

  it "records nothing outside a profiled request and never keeps keys" do
    profiler.current.measure = false
    cache.read("secret-key")
    expect(page[:custom_timing_stats]).to be_empty

    profiler.current.measure = true
    cache.read("secret-key")
    expect(page.to_json).not_to include("secret-key")

    profiler.current = nil
    expect(cache.read("a")).to be_nil
  end

  it "survives storage and appears in agent reports" do
    page.root.record_time(10)
    cache.write("a", 1)
    2.times { cache.read("a") }
    cache.read("b")
    loaded = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(page.to_storage_json)
    expect(loaded[:custom_timing_stats][type]).to include(count: 4, hits: 2, misses: 1)

    report = Rack::MiniProfiler::Agent::Report.new(loaded, detail: "default").body(max_bytes: 4096)
    expect(report.first).to match(/Rails cache 4x \S+ms \(2 hits, 1 miss\)/)
  end

  def include_attributes(expected)
    satisfy("include #{expected}") { |timer| timer.attributes >= expected }
  end
end
