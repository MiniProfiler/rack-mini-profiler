# frozen_string_literal: true

require 'stackprof'
require 'rack-mini-profiler'
require 'sinatra'
require 'sinatra/base'

class SampleStorage < Rack::MiniProfiler::MemoryStore
  def initialize(args)
    super
    @discourse = JSON.parse(File.read(File.join(__dir__, 'data.json')))
    @multipliers = [10, 100, 1000]
    @time_units = [1, 60, 3600, 3600 * 24]
    @time_multipliers = (1..60).to_a
  end

  # Keep the original Discourse recording on first load. AJAX requests use
  # their own stored timings and can be opened individually via share links.
  def load(id)
    page = super
    return page unless page && page[:request_path] == '/'
    # Reports must target the running demo, not the recorded Discourse URL.
    sample = recording(id)
    sample[:request_path] = page[:request_path]
    sample[:request_method] = page[:request_method]
    sample
  end

  def load_snapshot(id, _group_name)
    recording(id)
  end

  # Each demo response reports only its own id, even during concurrent bursts.
  def set_unviewed(_user, _id)
  end

  def fetch_snapshots_overview
    overview = {}
    snapshots.shuffle.each do |ss|
      group_name = "#{ss[:request_method]} #{ss[:request_path]}"
      group = overview[group_name]
      if group
        group[:worst_score] = ss.duration_ms if ss.duration_ms > group[:worst_score]
        group[:best_score] = ss.duration_ms if ss.duration_ms < group[:best_score]
        group[:snapshots_count] += 1
      else
        overview[group_name] = {
          worst_score: ss.duration_ms,
          best_score: ss.duration_ms,
          snapshots_count: 1
        }
      end
    end
    overview
  end

  def fetch_snapshots_group(group_name)
    snapshots.select do |snapshot|
      group_name == "#{snapshot[:request_method]} #{snapshot[:request_path]}"
    end
  end

  private

  def recording(id)
    Rack::MiniProfiler::TimerStruct::Page.from_hash(@discourse.merge('id' => id))
  end

  def snapshots
    return @sample_snapshots if @sample_snapshots
    methods = %w[POST GET DELETE PUT PATCH]
    paths = %w[
      topics#index
      topics#update
      topics#delete
      users#delete
      users#update
      users#index
      /some/fairly/long/path/here
    ]
    @sample_snapshots = methods.product(paths).map do |method, path|
      create_fake_snapshot(
        methods.sample,
        paths.sample,
        SecureRandom.rand * @multipliers.sample,
        ((Time.now.to_f - @time_units.sample * @time_multipliers.sample) * 1000).round
      )
    end
  end

  def create_fake_snapshot(method, path, duration, started_at)
    page = Rack::MiniProfiler::TimerStruct::Page.new({
      'PATH_INFO' => path,
      'REQUEST_METHOD' => method
    })
    page[:root].record_time(duration)
    page[:started_at] = started_at
    page[:sql_count] = (SecureRandom.rand * @multipliers.sample).round
    page[:custom_fields]["Application Version"] = SecureRandom.hex
    page[:custom_fields]["User"] = %w[Anon Logged-in].sample
    page
  end
end

Rack::MiniProfiler.config.enable_advanced_debugging_tools = true
Rack::MiniProfiler.config.storage = SampleStorage
Rack::MiniProfiler.config.storage_options = { expires_in: 1800, cleanup_cycle: 60 }
Rack::MiniProfiler.config.show_total_sql_count = true
Rack::MiniProfiler.config.skip_paths = %w[/demo.css /demo.js /favicon.ico]
Rack::MiniProfiler.config.backtrace_remove = "#{__dir__}/"
Rack::MiniProfiler.config.backtrace_includes = [/^sample\.rb:/]
Rack::MiniProfiler.config.snapshot_hidden_custom_fields += ["application Version"]
Rack::MiniProfiler.config.storage_failure = ->(e) do
  puts e
end

class Rack::MiniProfiler
  private

  def cache_control_value
    0
  end
end

class Sample < Sinatra::Base
  set :static, true
  use Rack::MiniProfiler

  def fib(n)
    return 1 if n <= 2
    fib(n - 1) + fib(n - 2)
  end

  get '/' do
    File.read(File.join(__dir__, 'index.html'))
  end

  get '/favicon.ico' do
    204
  end

  # Simulate database and cache latency without requiring either service.
  def query(sql, milliseconds)
    sleep(milliseconds / 1000.0)
    Rack::MiniProfiler.record_sql(sql, milliseconds)
  end

  before '/ajax/*' do
    Rack::MiniProfiler.authorize_request
    content_type :json
  end

  get '/ajax/unread' do
    Rack::MiniProfiler.step('Read cached notifications') do
      2.times { Rack::MiniProfiler.counter('redis') { sleep 0.004 } }
    end
    JSON.generate(unread: 3)
  end

  get '/ajax/topics' do
    Rack::MiniProfiler.step('Load latest topics') do
      Rack::MiniProfiler.counter('redis') { sleep 0.003 }
      query('SELECT id, title FROM topics ORDER BY bumped_at DESC LIMIT 20', 25)
      Rack::MiniProfiler.step('Load authors') do
        query('SELECT id, username FROM users WHERE id IN (1, 2, 3)', 12)
      end
      query('SELECT id, name FROM categories ORDER BY name', 8)
    end
    JSON.generate(topics: 20)
  end

  get '/ajax/slow' do
    Rack::MiniProfiler.step('Slow queries') do
      [60, 300, 500].each do |ms|
        query("SELECT pg_sleep(#{ms / 1000.0})", ms)
      end
    end
    JSON.generate(queries: 3)
  end

  get '/test_flamegraph' do
    5.times { |n| fib(31 + n); sleep 0.1 }
    +"This page is for testing flamegraphs. Append `?pp=flamegraph` to see a flamegraph for this page."
  end
end
