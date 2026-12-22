# frozen_string_literal: true

require "stackprof"
require "rack-mini-profiler"
require "sinatra"
require "sinatra/base"
require "sqlite3"
require "pg"
require "patches/db/pg"
require "redis_client"
require "mini_profiler/redis_middleware"
require "active_support"
require "active_support/cache"
require "mini_profiler/cache_timings"

class SampleStorage < Rack::MiniProfiler::MemoryStore
  def initialize(args)
    super
    @discourse = JSON.parse(File.read(File.join(__dir__, "data.json")))
    @multipliers = [10, 100, 1000]
    @time_units = [1, 60, 3600, 3600 * 24]
    @time_multipliers = (1..60).to_a
  end

  def load_snapshot(id, _group_name)
    recording(id)
  end

  # Only replace the browser's initial page, not an agent capture of the same
  # path. Keep the unviewed queue empty so each response reports only its ID.
  def set_unviewed(_user, id)
    page = self.load(id)
    return unless page && page[:request_path] == "/"
    sample = recording(id)
    # MemoryStore expires pages by monotonic milliseconds, not the recording's /Date(...)/ string.
    %i[started request_path request_method response_status].each { |key| sample[key] = page[key] }
    save(sample)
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
          snapshots_count: 1,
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
    Rack::MiniProfiler::TimerStruct::Page.from_hash(@discourse.merge("id" => id))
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
    @sample_snapshots =
      methods
        .product(paths)
        .map do |method, path|
          create_fake_snapshot(
            methods.sample,
            paths.sample,
            SecureRandom.rand * @multipliers.sample,
            ((Time.now.to_f - @time_units.sample * @time_multipliers.sample) * 1000).round,
          )
        end
  end

  def create_fake_snapshot(method, path, duration, started_at)
    page =
      Rack::MiniProfiler::TimerStruct::Page.new({ "PATH_INFO" => path, "REQUEST_METHOD" => method })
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
Rack::MiniProfiler.config.backtrace_ignores = [/\bbooks_query\b/, /[`'#]query'/]
Rack::MiniProfiler.config.snapshot_hidden_custom_fields += ["application Version"]
Rack::MiniProfiler.config.storage_failure = ->(e) { puts e }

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

  get "/" do
    File.read(File.join(__dir__, "index.html"))
  end

  get "/favicon.ico" do
    204
  end

  # Simulate database and cache latency without requiring either service.
  def query(sql, milliseconds)
    sleep(milliseconds / 1000.0)
    Rack::MiniProfiler.record_sql(sql, milliseconds)
  end

  before "/ajax/*" do
    Rack::MiniProfiler.authorize_request
    content_type :json
  end

  get "/ajax/unread" do
    Rack::MiniProfiler.step("Read cached notifications") do
      2.times { Rack::MiniProfiler.counter("redis") { sleep 0.004 } }
    end
    JSON.generate(unread: 3)
  end

  get "/ajax/topics" do
    Rack::MiniProfiler.step("Load latest topics") do
      Rack::MiniProfiler.counter("redis") { sleep 0.003 }
      query("SELECT id, title FROM topics ORDER BY bumped_at DESC LIMIT 20", 25)
      Rack::MiniProfiler.step("Load authors") do
        query("SELECT id, username FROM users WHERE id IN (1, 2, 3)", 12)
      end
      query("SELECT id, name FROM categories ORDER BY name", 8)
    end
    JSON.generate(topics: 20)
  end

  # A real ActiveSupport store with a simulated network hop. Entries expire, so
  # repeating the request shows misses, then hits.
  class DemoCache < ActiveSupport::Cache::MemoryStore
    private

    def read_entry(...)
      sleep 0.001
      super
    end

    def write_entry(...)
      sleep 0.001
      super
    end
  end
  CACHE = DemoCache.new(expires_in: 10)

  # In a Rails app the profiler's railtie does this.
  Rack::MiniProfiler::CacheTimings::EVENTS.each do |event|
    ActiveSupport::Notifications.monotonic_subscribe(event) do |_, start, finish, _, payload|
      Rack::MiniProfiler::CacheTimings.record((finish - start) * 1000, payload)
    end
  end

  get "/ajax/cached" do
    Rack::MiniProfiler.step("topics/index") do
      (1..8).each do |id|
        Rack::MiniProfiler.step("topics/_card") do
          CACHE.fetch("topic-card/#{id}") do
            query("SELECT title FROM topics WHERE id = #{id}", 4)
            "Topic #{id}"
          end
        end
      end
    end
    JSON.generate(topics: 8)
  end

  get "/ajax/slow" do
    Rack::MiniProfiler.step("Slow queries") do
      [60, 300, 500].each { |ms| query("SELECT pg_sleep(#{ms / 1000.0})", ms) }
    end
    JSON.generate(queries: 3)
  end

  # Seed once outside request timings. Puma threads share this in-memory database.
  BOOKS_DB = SQLite3::Database.new(":memory:")
  BOOKS_LOCK = Mutex.new
  BOOKS_DB.execute("CREATE TABLE authors (id INTEGER PRIMARY KEY, name TEXT)")
  BOOKS_DB.execute("CREATE TABLE books (id INTEGER PRIMARY KEY, title TEXT, author_id INTEGER)")
  10.times { |i| BOOKS_DB.execute("INSERT INTO authors VALUES (?, ?)", [i + 1, "Author #{i + 1}"]) }
  50.times do |i|
    BOOKS_DB.execute("INSERT INTO books VALUES (?, ?, ?)", [i + 1, "Book #{i + 1}", i % 10 + 1])
  end

  def books_query(sql)
    # Keep sub-millisecond precision: even 50 in-memory lookups can round to 0ms individually.
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    rows = BOOKS_LOCK.synchronize { BOOKS_DB.execute(sql) }
    Rack::MiniProfiler.record_sql(
      sql,
      (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000,
      round_trips: 0,
    )
    rows
  end

  def books_page(preload:)
    books =
      Rack::MiniProfiler.step("Load books") do
        books_query("SELECT title, author_id FROM books ORDER BY id")
      end
    if preload
      authors =
        Rack::MiniProfiler.step("Preload authors") do
          books_query("SELECT id, name FROM authors").to_h
        end
    end

    rows =
      Rack::MiniProfiler.step("books/index") do
        books.map do |title, author_id|
          Rack::MiniProfiler.step("books/_book") do
            name =
              if authors
                authors.fetch(author_id)
              else
                books_query("SELECT name FROM authors WHERE id = #{author_id}").dig(0, 0)
              end
            "<li>#{title} by #{name}</li>"
          end
        end
      end
    "<html><body><h1>Books</h1><ol>#{rows.join}</ol></body></html>"
  end

  get "/books" do
    books_page(preload: false)
  end

  get "/books/preloaded" do
    books_page(preload: true)
  end

  # Generate the same 50 books in PostgreSQL without creating tables or writing
  # to the demo database. Only the send/read order changes between these routes.
  PG_BOOKS = "SELECT 'Book ' || i, (i - 1) % 10 + 1 FROM generate_series(1, 50) AS i ORDER BY i"
  PG_AUTHOR = "SELECT 'Author ' || id FROM generate_series(1, 10) AS id WHERE id = $1::int"

  def pg_authors(db, books, pipelined)
    return books.map { |_, id| db.exec_params(PG_AUTHOR, [id]).getvalue(0, 0) } unless pipelined

    db.enter_pipeline_mode
    books.each { |_, id| db.send_query_params(PG_AUTHOR, [id]) }
    db.pipeline_sync
    names = books.map { db.get_last_result.getvalue(0, 0) }
    raise "Missing pipeline sync" unless db.get_result.result_status == PG::PGRES_PIPELINE_SYNC
    db.get_result # consume the terminating nil
    db.exit_pipeline_mode
    names
  end

  def redis_books(books, pipelined)
    # Optional read-only cache probes. No keys are created or modified.
    client =
      RedisClient.config(
        url: ENV.fetch("BOOKS_REDIS_URL"),
        protocol: 2,
        middlewares: [Rack::MiniProfiler::RedisMiddleware],
      ).new_client
    probe = ->(redis) do
      books.each_index { |i| redis.call("EXISTS", "mini-profiler:book:#{i + 1}") }
    end
    pipelined ? client.pipelined(&probe) : probe.call(client)
  ensure
    client&.close
  end

  get %r{/books/(?<mode>sequential|pipelined)} do
    pipelined = params[:mode] == "pipelined"
    PG.connect(ENV.fetch("BOOKS_PG_URL", "dbname=postgres"), connect_timeout: 3) do |db|
      books = Rack::MiniProfiler.step("Load books") { db.exec(PG_BOOKS).values }
      names = Rack::MiniProfiler.step("Load authors") { pg_authors(db, books, pipelined) }
      if ENV["BOOKS_REDIS_URL"]
        Rack::MiniProfiler.step("Check book cache") { redis_books(books, pipelined) }
      end
      rows = books.each_with_index.map { |(title, _), i| "<li>#{title} by #{names[i]}</li>" }
      "<html><body><h1>Books</h1><ol>#{rows.join}</ol></body></html>"
    end
  rescue PG::ConnectionBad
    halt 503, "Start PostgreSQL locally or set BOOKS_PG_URL and restart the playground."
  rescue RedisClient::ConnectionError
    halt 503, "Check BOOKS_REDIS_URL or unset it and restart the playground."
  end

  # Two simulated N+1s that interleave: each topic looks up its author, then its category.
  get "/ajax/n_plus_one" do
    topics =
      Rack::MiniProfiler.step("Load topics") do
        query("SELECT id, user_id, category_id FROM topics ORDER BY bumped_at DESC LIMIT 12", 6)
        (1..12).map { |id| [id, id % 5 + 1, id % 3 + 1] }
      end
    Rack::MiniProfiler.step("topics/index") do
      topics.each do |_id, user_id, category_id|
        Rack::MiniProfiler.step("topics/_topic") do
          query("SELECT username FROM users WHERE id = #{user_id}", 2)
          query("SELECT name FROM categories WHERE id = #{category_id}", 1)
        end
      end
    end
    JSON.generate(topics: topics.size)
  end

  get "/test_flamegraph" do
    5.times do |n|
      fib(31 + n)
      sleep 0.1
    end
    +"This page is for testing flamegraphs. Append `?pp=flamegraph` to see a flamegraph for this page."
  end
end
