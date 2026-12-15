# frozen_string_literal: true

require "mini_profiler/redis_middleware"

RSpec.describe Rack::MiniProfiler do
  let(:profiler) { described_class }
  let(:page) { profiler.current.page_struct }

  before do
    profiler.create_current
    profiler.authorize_request
  end

  after do
    profiler.current = nil
    profiler.deauthorize_request
  end

  it "counts database calls, excluding cached results and explicitly local SQL" do
    profiler.record_sql("SELECT 1", 1)
    profiler.record_sql("SELECT 1", 1, nil, true)
    profiler.record_sql("SELECT 2", 1, round_trips: 0)
    expect(page[:sql_count]).to eq(3)
    expect(page[:cached_sql_count]).to eq(1)
    expect(page[:db_round_trips]).to eq(1)
    expect(
      Rack::MiniProfiler::TimerStruct::Page.from_storage_json(page.to_storage_json)[
        :db_round_trips
      ],
    ).to eq(1)
  end

  it "counts Redis commands separately while charging duration once per batch, even after reparenting" do
    profiler.counter("Redis", 2)
    profiler.counter("Redis", 3, commands: 50)
    child = page.root.add_child("cache")
    page.root.move_custom("Redis", page.root.custom_timings["Redis"].last, child)
    expect(page.root[:custom_timing_stats]["Redis"]).to eq(count: 1, duration: 2)
    expect(child[:custom_timing_stats]["Redis"]).to eq(count: 50, duration: 3)
    expect(page[:custom_timing_stats]["Redis"]).to eq(count: 51, duration: 5, round_trips: 2)
  end

  it "measures redis-client calls without storing arguments or changing driver results" do
    middleware =
      Class
        .new do
          def call(command, _config)
            yield command
          end
          alias_method :call_pipelined, :call
          prepend Rack::MiniProfiler::RedisMiddleware
        end
        .new

    expect(middleware.call(%w[GET private-key], nil) { :answer }).to eq(:answer)
    commands = Array.new(5) { %w[GET private-key] }
    expect(middleware.call_pipelined(commands, nil) { |batch| batch.size }).to eq(5)
    middleware.call_pipelined([], nil) { [] }
    profiler.current.measure = false
    middleware.call(["PING"], nil) { "PONG" }
    expect(page[:custom_timing_stats]["redis"]).to include(count: 6, round_trips: 2)
    expect(page.to_storage_json).not_to include("private-key")
  end
end
