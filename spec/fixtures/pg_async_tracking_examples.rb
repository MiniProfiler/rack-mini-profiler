# frozen_string_literal: true

# This fixture is loaded only by the isolated integration test subprocesses.
require "pg"
require "timeout"

connect =
  lambda do |&block|
    PG.connect(
      ENV.fetch("RACK_MINI_PROFILER_PG_TEST_URL"),
      connect_timeout: 5,
      options: "-c statement_timeout=5000",
      &block
    )
  end

block_contract =
  lambda do |conn, reader|
    yielded = []
    conn.send_query("SELECT 42")
    returned =
      conn.public_send(reader) do |result|
        yielded << [result, result.values]
        :block_value
      end
    returned_snapshot =
      if returned.is_a?(PG::Result)
        [returned.class, returned.cleared?, returned.cleared? ? nil : returned.values]
      else
        returned
      end

    [
      yielded.map { |result, rows| [result.class, result.cleared?, rows] },
      returned_snapshot,
      conn.public_send(reader) { :unexpected_yield },
    ]
  ensure
    [returned, *yielded.map(&:first)].each do |result|
      result.clear if result.is_a?(PG::Result) && !result.cleared?
    end
  end

RSpec.shared_context "live PostgreSQL connection" do |before_pg_patch = nil|
  around do |example|
    connect.call do |conn|
      @conn = conn
      before_pg_patch&.call(conn)
      require "rack-mini-profiler"
      example.run
    ensure
      if defined?(Rack::MiniProfiler)
        Rack::MiniProfiler.current = nil
        Rack::MiniProfiler.deauthorize_request
      end
    end
  end

  def start_profiling
    Rack::MiniProfiler.authorize_request
    @page = Rack::MiniProfiler.create_current.page_struct
  end

  def recorded_statements
    @page.root.sql_timings.map { |timing| timing[:formatted_command_string] }
  end

  def expect_sql_totals(count, round_trips: count)
    timings = @page.root.sql_timings
    total = timings.sum { |timing| timing[:duration_milliseconds] }
    expect(timings.size).to eq(count)
    expect(@page[:sql_count]).to eq(count)
    expect(@page[:db_round_trips]).to eq(round_trips)
    expect(@page.root[:sql_timings_duration_milliseconds]).to be_within(0.1).of(total)
    expect(@page[:duration_milliseconds_in_sql]).to be_within(0.1).of(total)
  end

  def timed
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    [result, (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000]
  end

  def expect_result_status(result, status)
    expect(result).to be_an_instance_of(PG::Result)
    expect(result.result_status).to eq(status)
    yield result if block_given?
  ensure
    result.clear if result.is_a?(PG::Result) && !result.cleared?
  end

  def expect_statement(result, statement, optional: false)
    timing = result.instance_variable_get(:@miniprofiler_sql_id)
    expect(timing&.[](:formatted_command_string)).to eq(statement) unless optional && timing.nil?
    timing
  end

  def expect_row(result, value, statement, timing_optional: false)
    expect_result_status(result, PG::PGRES_TUPLES_OK) do |row|
      expect(row.getvalue(0, 0)).to eq(value.to_s)
      expect_statement(row, statement, optional: timing_optional)
    end
  end

  def finish_pipeline(reader = :get_result)
    expect_result_status(@conn.public_send(reader), PG::PGRES_PIPELINE_SYNC)
    expect(@conn.get_result).to be_nil
    @conn.exit_pipeline_mode
    expect(@conn.pipeline_status).to eq(PG::PQ_PIPELINE_OFF)
    expect(@conn.transaction_status).to eq(PG::PQTRANS_IDLE)
  end
end

RSpec.shared_examples "async SQL profiling with ruby-pg" do
  include_context "live PostgreSQL connection"

  # Some pg readers ignore blocks even though the documentation mentions them.
  # Capture what this version actually does before rack-mini-profiler loads.
  native_contracts =
    connect.call do |conn|
      %i[get_result get_last_result sync_get_result].to_h do |reader|
        [reader, block_contract.call(conn, reader)]
      end
    end

  frozen_operations = {
    enter_pipeline_mode: ->(_conn) {},
    exit_pipeline_mode: ->(conn) { conn.enter_pipeline_mode },
    sync_get_last_result: ->(conn) { conn.send_query("SELECT 79") },
  }
  frozen_contract =
    lambda do |operation, setup|
      # PG#finish cannot close a frozen connection. Leave these connections to
      # the isolated worker process instead of using PG.connect's block cleanup.
      conn = connect.call
      setup.call(conn)
      conn.freeze
      ivars = conn.instance_variables
      result = conn.public_send(operation)
      returned =
        result.is_a?(PG::Result) ? [result.class, result.result_status, result.values] : result
      [returned, conn.pipeline_status, conn.instance_variables == ivars]
    ensure
      result.clear if result.is_a?(PG::Result)
    end
  native_frozen_contracts =
    frozen_operations.to_h do |operation, setup|
      [operation, frozen_contract.call(operation, setup)]
    end

  frozen_operations.each do |operation, setup|
    it "preserves #{operation} on a frozen connection without changing its instance variables" do
      start_profiling
      expect(frozen_contract.call(operation, setup)).to eq(native_frozen_contracts.fetch(operation))
    end
  end

  it "does not raise if a notice processor freezes the connection during prepare" do
    conn = connect.call
    conn.exec("SET client_min_messages = notice").clear
    conn.set_notice_processor { conn.freeze }

    result = conn.sync_prepare("notice_probe", "SELECT 1 AS #{"x" * 72}")
    expect_result_status(result, PG::PGRES_COMMAND_OK)
    expect(conn).to be_frozen
  ensure
    conn&.finish unless conn&.frozen?
  end

  string_like =
    Class.new do
      def initialize(text)
        @text = text
      end

      def to_str
        @text
      end

      def to_s
        raise "pg only needs to_str"
      end
    end

  %i[get_result get_last_result sync_get_result].each do |reader|
    it "preserves the block behavior and result ownership of #{reader}" do
      start_profiling
      expect(block_contract.call(@conn, reader)).to eq(native_contracts.fetch(reader))
    end
  end

  it "clears the native sync_get_result result if the caller block raises" do
    start_profiling
    @conn.send_query("SELECT 42")
    yielded_result = nil
    expect do
      @conn.sync_get_result do |result|
        yielded_result = result
        expect(result.getvalue(0, 0)).to eq("42")
        raise "caller error"
      end
    end.to raise_error(RuntimeError, "caller error")
    expect(yielded_result).to be_cleared
    expect(@conn.sync_get_result).to be_nil
  end

  [
    [:send_query, :get_result, false],
    [:send_query_params, :get_last_result, false],
    [:send_query_params, :get_result, true],
  ].each do |sender, reader, block_first|
    it "includes the wait from #{sender} then #{"block and " if block_first}#{reader} once" do
      start_profiling
      args =
        (
          if sender == :send_query
            ["SELECT 7 FROM pg_sleep(0.25)"]
          else
            ["SELECT $1::int FROM pg_sleep(0.25)", [7]]
          end
        )
      (ready, result, boundary), wall_ms =
        timed do
          @conn.public_send(sender, *args)
          ready = @conn.block if block_first
          [ready, @conn.public_send(reader), @conn.get_result]
        end

      expect(ready).to eq(true) if block_first
      expect(boundary).to be_nil
      timing = expect_row(result, 7, args.first)
      expect(@page.root.sql_timings).to eq([timing])
      expect(wall_ms).to be >= 150
      expect(timing[:first_fetch_duration_milliseconds]).to be_within(75).of(wall_ms)
      expect(timing[:duration_milliseconds]).to be_within(75).of(wall_ms)
      expect_sql_totals(1)
      expect(@page.root.custom_timings).to be_empty
    end
  end

  it "does not include a caller-managed socket wait in the SQL duration" do
    start_profiling
    sql = "SELECT $1::int FROM pg_sleep(0.25)"
    _, wall_ms =
      timed do
        @conn.send_query_params(sql, [8])
        while @conn.is_busy
          raise "Timed out waiting for PostgreSQL" unless IO.select([@conn.socket_io], nil, nil, 5)
          @conn.consume_input
        end
      end

    timing = expect_row(@conn.get_result, 8, sql)
    expect(@conn.get_result).to be_nil
    expect(wall_ms).to be >= 150
    expect(timing[:first_fetch_duration_milliseconds]).to be < wall_ms / 2
    expect(timing[:duration_milliseconds]).to be < wall_ms / 2
    expect_sql_totals(1)
  end

  it "keeps tracking the pending result when pg rejects a second send" do
    start_profiling
    @conn.send_query("SELECT 81")
    expect { @conn.send_query_params("SELECT 82", []) }.to raise_error(PG::UnableToSend)

    expect_row(@conn.get_result, 81, "SELECT 81")
    expect(@conn.get_result).to be_nil
    expect(recorded_statements).to eq(["SELECT 81"])
    expect_sql_totals(1)
  end

  %i[send_query send_query_params].each do |sender|
    it "preserves #{sender} with SQL that pg accepts via to_str instead of to_s" do
      start_profiling
      if sender == :send_query
        @conn.send_query(string_like.new("SELECT 71"))
      else
        @conn.send_query_params(string_like.new("SELECT $1::int"), [71])
      end

      expect_result_status(@conn.get_last_result, PG::PGRES_TUPLES_OK) do |row|
        expect(row.values).to eq([["71"]])
      end
      @conn.send_query("SELECT 72")
      expect_row(@conn.get_last_result, 72, "SELECT 72")
    end
  end

  it "preserves async execution of a prepared statement with a name accepted via to_str" do
    start_profiling
    name = string_like.new("tracked")
    @conn.send_prepare(name, "SELECT $1::int + 10")
    expect_result_status(@conn.get_last_result, PG::PGRES_COMMAND_OK)
    @conn.send_query_prepared(name, [63])
    expect_result_status(@conn.get_last_result, PG::PGRES_TUPLES_OK) do |row|
      expect(row.values).to eq([["73"]])
    end
    @conn.send_query("SELECT 74")
    expect_row(@conn.get_last_result, 74, "SELECT 74")
  end

  it "records send_prepare separately without replacing acknowledged SQL on a rejected duplicate" do
    start_profiling
    sql = "SELECT $1::int + 10"
    rejected_sql = "SELECT $1::int + 100"
    @conn.send_prepare("tracked", sql)
    expect_result_status(@conn.get_last_result, PG::PGRES_COMMAND_OK)
    expect(recorded_statements).to eq([sql])

    @conn.send_prepare("tracked", rejected_sql)
    expect { @conn.get_last_result }.to raise_error(PG::Error) do |error|
      expect_result_status(error.result, PG::PGRES_FATAL_ERROR) do |result|
        expect(result.error_field(PG::Result::PG_DIAG_SQLSTATE)).to eq("42P05")
      end
    end

    @conn.send_query_prepared("tracked", [5])
    execution = expect_row(@conn.get_last_result, 15, sql)
    expect(recorded_statements).to eq([sql, rejected_sql, sql])
    expect_sql_totals(3)
    expect(execution).to equal(@page.root.sql_timings.last)
  end

  it "maps a prepared execution whose prepare was acknowledged before profiling" do
    sql = "SELECT $1::int + 40"
    @conn.send_prepare("tracked", sql)
    expect_result_status(@conn.get_result, PG::PGRES_COMMAND_OK)
    expect(@conn.async_get_result).to be_nil

    start_profiling
    @conn.send_query_prepared("tracked", [6])
    expect_row(@conn.get_last_result, 46, sql)
    expect(recorded_statements).to eq([sql])
  end

  it "resolves a prepared execution sent in the same pipeline as send_prepare" do
    start_profiling
    sql = "SELECT $1::int + 20"
    @conn.enter_pipeline_mode
    @conn.send_prepare("tracked", sql)
    @conn.send_query_prepared("tracked", [6])
    @conn.pipeline_sync

    expect_result_status(@conn.get_result, PG::PGRES_COMMAND_OK)
    expect(@conn.get_result).to be_nil
    execution = expect_row(@conn.get_result, 26, sql)
    expect(@conn.get_result).to be_nil
    finish_pipeline
    expect(recorded_statements).to eq([sql, sql])
    expect_sql_totals(2, round_trips: 1)
    expect(execution).to equal(@page.root.sql_timings.last)
  end

  it "counts two drained batches in one pipeline as two round trips" do
    start_profiling
    @conn.enter_pipeline_mode
    2.times do |i|
      @conn.send_query_params("SELECT 41", [])
      @conn.send_query_params("SELECT 42", [])
      @conn.pipeline_sync
      expect_sql_totals(2 * (i + 1), round_trips: i + 1)

      expect_row(@conn.get_last_result, 41, "SELECT 41")
      expect_row(@conn.async_get_result, 42, "SELECT 42")
      expect(@conn.get_result).to be_nil
      expect_result_status(@conn.get_result, PG::PGRES_PIPELINE_SYNC)
      expect(@conn.get_result).to be_nil
    end
    @conn.exit_pipeline_mode
    expect_sql_totals(4, round_trips: 2)
    expect(@page.root.sql_timings.map { |sql| sql[:pipelined] }).to eq([true] * 4)
  end

  it "starts another batch after blocking even before reading the first result" do
    start_profiling
    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 43", [])
    @conn.pipeline_sync
    expect(@conn.block).to eq(true)
    @conn.send_query_params("SELECT 44", [])
    @conn.pipeline_sync

    expect_row(@conn.get_last_result, 43, "SELECT 43")
    expect_result_status(@conn.get_result, PG::PGRES_PIPELINE_SYNC)
    expect_row(@conn.get_last_result, 44, "SELECT 44")
    finish_pipeline
    expect_sql_totals(2)
  end

  it "counts the first measured send on each page sharing a pipeline batch" do
    start_profiling
    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 45", [])
    expect_sql_totals(1)
    start_profiling
    @conn.send_query_params("SELECT 46", [])
    @conn.send_query_params("SELECT 47", [])
    @conn.pipeline_sync

    expect_row(@conn.get_last_result, 45, nil)
    expect_row(@conn.get_last_result, 46, "SELECT 46")
    expect_row(@conn.get_last_result, 47, "SELECT 47")
    finish_pipeline
    expect_sql_totals(2, round_trips: 1)
  end

  it "does not use an old unnamed prepare after an extended query replaces it" do
    start_profiling
    @conn.send_prepare("", "SELECT 41")
    expect_result_status(@conn.get_last_result, PG::PGRES_COMMAND_OK)
    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 42", [])
    @conn.send_query_prepared("", [])
    @conn.pipeline_sync

    expect_row(@conn.get_result, 42, "SELECT 42")
    expect(@conn.get_result).to be_nil
    expect_row(@conn.get_result, 42, "")
    expect(@conn.get_result).to be_nil
    finish_pipeline
  end

  it "keeps pipeline results aligned through unmeasured commands, mixed readers, and a server error" do
    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 31", [])
    # Flush the leading result before the slow query so the wait is observable
    # in a reader for a command that has a SQL timing.
    @conn.send_flush_request
    start_profiling
    slow_sql = "SELECT 32 FROM pg_sleep(0.25)"
    error_sql = "SELECT 1 / 0"
    aborted_sql = "SELECT 33"
    @conn.send_query_params(slow_sql, [])
    @conn.send_query_params(error_sql, [])
    @conn.send_query_params(aborted_sql, [])
    @conn.pipeline_sync
    @conn.send_query_params("SELECT 34", [])
    @conn.pipeline_sync

    (leading_result, leading_boundary, result, boundary), wall_ms =
      timed { [@conn.get_result, @conn.async_get_result, @conn.async_get_result, @conn.get_result] }
    expect_row(leading_result, 31, nil)
    expect(leading_boundary).to be_nil
    timing = expect_row(result, 32, slow_sql)
    expect(boundary).to be_nil
    expect { @conn.get_last_result }.to raise_error(PG::DivisionByZero) do |error|
      expect_result_status(error.result, PG::PGRES_FATAL_ERROR) do |row|
        expect_statement(row, error_sql)
      end
    end
    expect(@conn.pipeline_status).to eq(PG::PQ_PIPELINE_ABORTED)
    expect_result_status(@conn.get_result, PG::PGRES_PIPELINE_ABORTED) do |row|
      expect_statement(row, aborted_sql)
    end
    expect(@conn.async_get_result).to be_nil
    expect_result_status(@conn.sync_get_result, PG::PGRES_PIPELINE_SYNC) do |row|
      expect_statement(row, nil)
    end
    expect(@conn.pipeline_status).to eq(PG::PQ_PIPELINE_ON)
    expect_row(@conn.get_last_result, 34, "SELECT 34")
    finish_pipeline(:get_last_result)

    expect(recorded_statements).to eq([slow_sql, error_sql, aborted_sql, "SELECT 34"])
    expect(wall_ms).to be >= 150
    wait = @page[:custom_timing_stats].fetch("PostgreSQL pipeline wait")
    expect(wait[:duration]).to be_within(75).of(wall_ms)
    expect(timing[:first_fetch_duration_milliseconds]).to be < wall_ms / 2
    expect(@page[:duration_milliseconds_in_sql]).to be < wall_ms / 2
    expect_sql_totals(4, round_trips: 1)
  end

  {
    "returned result" => "SELECT 75",
    "native division-by-zero error" => "SELECT 1 / 0",
  }.each do |outcome, sql|
    it "preserves the #{outcome} when deferred backtrace formatting fails" do
      config = Rack::MiniProfiler.config
      original_threshold = config.backtrace_threshold_ms
      original_remove = config.backtrace_remove
      config.backtrace_threshold_ms = Float::INFINITY
      config.backtrace_remove = /\xFF/n # Incompatible with the UTF-8 filename in the backtrace.
      start_profiling
      eval("@conn.send_query(sql)", binding, "café.rb")

      timing = @page.root.sql_timings.fetch(0)
      expect(timing[:stack_trace_snippet]).to be_nil
      config.backtrace_threshold_ms = timing[:duration_milliseconds] + 10
      # Cross the threshold on the real read without depending on scheduling.
      allow(SqlPatches).to receive(:elapsed_time).and_return(20.0)
      expect(timing).to receive(:format_backtrace).and_call_original

      if outcome == "returned result"
        expect_row(@conn.get_last_result, 75, sql)
      else
        expect { @conn.get_last_result }.to raise_error(PG::DivisionByZero) do |error|
          expect(error.connection).to equal(@conn)
          expect_result_status(error.result, PG::PGRES_FATAL_ERROR) do |result|
            expect(result.error_field(PG::Result::PG_DIAG_SQLSTATE)).to eq("22012")
          end
        end
      end
      expect(timing[:stack_trace_snippet]).to be_nil

      allow(SqlPatches).to receive(:elapsed_time).and_call_original
      config.backtrace_threshold_ms = original_threshold
      config.backtrace_remove = original_remove
      @conn.send_query("SELECT 76")
      expect_row(@conn.get_last_result, 76, "SELECT 76")
      expect(recorded_statements).to eq([sql, "SELECT 76"])
    ensure
      config.backtrace_threshold_ms = original_threshold
      config.backtrace_remove = original_remove
    end
  end

  it "keeps pipeline labels aligned when bind inspection sends another command" do
    config = Rack::MiniProfiler.config
    max_sql_param_length = config.max_sql_param_length
    config.max_sql_param_length = 20
    start_profiling
    conn = @conn
    conn.enter_pipeline_mode
    sql = "SELECT $1::int"
    nested_sql = "SELECT 82"
    sent_nested = false
    binds = [81]
    binds.define_singleton_method(:map) do |&block|
      conn.send_query_params(nested_sql, [])
      sent_nested = true
      super(&block)
    end

    conn.send_query_params(sql, binds)
    conn.pipeline_sync

    expect_row(conn.get_result, 81, sql)
    expect(conn.get_result).to be_nil
    # A profiler that avoids custom bind accessors need not send the second query.
    if sent_nested
      expect_row(conn.get_result, 82, nested_sql)
      expect(conn.get_result).to be_nil
    end
    finish_pipeline
    expect(recorded_statements).to match_array(sent_nested ? [sql, nested_sql] : [sql])
    expect_sql_totals(sent_nested ? 2 : 1, round_trips: 1)
  ensure
    config.max_sql_param_length = max_sql_param_length
  end

  it "does not attach an already-drained command to a later pipeline result" do
    config = Rack::MiniProfiler.config
    max_sql_param_length = config.max_sql_param_length
    config.max_sql_param_length = 20
    start_profiling
    conn = @conn
    conn.enter_pipeline_mode
    sql = "SELECT $1::int"
    drained = nil
    binds = [83]
    binds.define_singleton_method(:map) do |&block|
      drained = []
      conn.pipeline_sync
      3.times { drained << conn.get_result }
      super(&block)
    end

    conn.send_query_params(sql, binds)
    conn.send_query_params("SELECT 84", [])
    conn.pipeline_sync

    if drained
      expect_row(drained[0], 83, sql, timing_optional: true)
      expect(drained[1]).to be_nil
      expect_result_status(drained[2], PG::PGRES_PIPELINE_SYNC)
    else
      expect_row(conn.get_result, 83, sql)
      expect(conn.get_result).to be_nil
    end
    expect_row(conn.get_result, 84, "SELECT 84")
    expect(conn.get_result).to be_nil
    finish_pipeline
    expect_sql_totals(2, round_trips: drained ? 2 : 1)
  ensure
    config.max_sql_param_length = max_sql_param_length
  end

  it "does not record a SQL timing in a context activated by bind inspection" do
    config = Rack::MiniProfiler.config
    max_sql_param_length = config.max_sql_param_length
    config.max_sql_param_length = 20
    start_profiling
    profiler = Rack::MiniProfiler
    replacement = nil
    binds = [85]
    binds.define_singleton_method(:map) do |&block|
      replacement = profiler.create_current
      super(&block)
    end

    @conn.send_query_params("SELECT $1::int", binds)
    expect_row(@conn.get_last_result, 85, nil)
    expect(replacement.page_struct.root.sql_timings).to be_empty
    expect(recorded_statements).to be_empty
  ensure
    config.max_sql_param_length = max_sql_param_length
  end

  it "keeps pipeline results aligned when a valid bind cannot be profiled" do
    config = Rack::MiniProfiler.config
    max_sql_param_length = config.max_sql_param_length
    config.max_sql_param_length = 20
    start_profiling
    bind = +"77"
    # pg uses the String value; the profiler also accepts name/value objects.
    def bind.name
      raise "unexpected bind name"
    end

    def bind.value
      self
    end

    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT $1::int", [bind])
    @conn.send_query_params("SELECT 78", [])
    @conn.pipeline_sync

    expect_row(@conn.get_result, 77, "SELECT $1::int", timing_optional: true)
    expect(@conn.get_result).to be_nil
    expect_row(@conn.get_result, 78, "SELECT 78")
    expect(@conn.get_result).to be_nil
    finish_pipeline
    expect(@page[:db_round_trips]).to eq(1)
  ensure
    config.max_sql_param_length = max_sql_param_length
  end

  it "does not attach the next SQL statement to the result of a timed-out exec_params" do
    start_profiling
    @conn.enter_pipeline_mode
    # Without Flush or Sync, pg can queue this command but blocks waiting for its result.
    expect do Timeout.timeout(0.12) { @conn.exec_params("SELECT 333", []) } end.to raise_error(
      Timeout::Error,
    )
    @conn.send_query_params("SELECT 444", [])
    @conn.pipeline_sync

    expect_row(@conn.get_result, 333, "SELECT 333", timing_optional: true)
    expect(@conn.get_result).to be_nil
    expect_row(@conn.get_result, 444, "SELECT 444", timing_optional: true)
    expect(@conn.get_result).to be_nil
    finish_pipeline

    @conn.send_query("SELECT 445")
    expect_row(@conn.get_last_result, 445, "SELECT 445")
  end

  it "allows normal pg operations on a connection created inside a Ractor" do
    skip "This Ruby does not support Ractors" unless defined?(Ractor.make_shareable)

    worker =
      Ractor.new(ENV.fetch("RACK_MINI_PROFILER_PG_TEST_URL")) do |url|
        PG.connect(url, connect_timeout: 5) do |conn|
          conn.enter_pipeline_mode
          conn.send_query_params("SELECT 61", [])
          conn.pipeline_sync
          result = conn.get_last_result
          rows = result.values
          conn.get_result.clear # Sync marker
          conn.get_result
          conn.exit_pipeline_mode
          rows
        ensure
          result&.clear
        end
      end

    expect(worker.respond_to?(:value) ? worker.value : worker.take).to eq([["61"]])
  end

  it "does not attach a discarded command to the next pipeline result" do
    start_profiling
    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 51", [])
    @conn.send_query_params("SELECT 52", [])
    @conn.pipeline_sync

    expect(@conn.discard_results).to eq(true)
    expect_row(@conn.get_result, 52, "SELECT 52", timing_optional: true)
    expect(@conn.get_result).to be_nil
    finish_pipeline
    @conn.send_query("SELECT 53")
    expect_row(@conn.get_last_result, 53, "SELECT 53")
  end
end

RSpec.shared_examples "async SQL profiling with a pre-existing prepend" do
  wrapper =
    Module.new do
      attr_reader :wrapped_sends, :wrapped_reads
      attr_accessor :read_reentry, :prepare_reentry

      def send_query(...)
        @wrapped_sends = (@wrapped_sends || 0) + 1
        super
      end

      def get_result(...)
        @wrapped_reads = (@wrapped_reads || 0) + 1
        result = super
        if result&.result_status == PG::PGRES_TUPLES_OK && result.getvalue(0, 0) == "108"
          result.clear
          get_result # The discarded command's boundary.
          get_result
        else
          result
        end
      end

      def send_query_params(sql, ...)
        result = super
        send_query_params("SELECT 106", []) if sql == "SELECT 105"
        result
      end

      def sync_get_result(...)
        if read_reentry
          self.read_reentry = false
          send_query_params("SELECT 110", [])
          pipeline_sync
          result = super
          super # The nested command's boundary.
          result
        else
          super
        end
      end

      def sync_prepare(name, ...)
        result = super
        if prepare_reentry
          self.prepare_reentry = false
          reset
          sync_prepare(name, "SELECT 112").clear
        end
        result
      end
    end
  include_context "live PostgreSQL connection", ->(_conn) { PG::Connection.prepend(wrapper) }

  it "profiles queries once without re-entering the pre-existing wrappers" do
    start_profiling
    @conn.send_query("SELECT 101")
    timing = expect_row(@conn.get_result, 101, "SELECT 101")
    expect(@conn.get_result).to be_nil
    expect(@conn.wrapped_sends).to eq(1)
    expect(@conn.wrapped_reads).to eq(2)
    expect(@page.root.sql_timings).to eq([timing])
    expect_sql_totals(1)
  end

  it "does not swap pipeline labels when a driver wrapper sends another query before returning" do
    start_profiling
    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 105", []) # The other wrapper sends SELECT 106 before returning.
    @conn.pipeline_sync

    expect_row(@conn.get_result, 105, "SELECT 105", timing_optional: true)
    expect(@conn.get_result).to be_nil
    expect_row(@conn.get_result, 106, "SELECT 106", timing_optional: true)
    expect(@conn.get_result).to be_nil
    finish_pipeline

    @conn.send_query("SELECT 107")
    expect_row(@conn.get_last_result, 107, "SELECT 107")
  end

  it "does not attach the discarded command to a result returned by a nested reader" do
    start_profiling
    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 108", []) # The other wrapper consumes this result.
    @conn.send_query_params("SELECT 109", [])
    @conn.pipeline_sync

    expect_row(@conn.get_result, 109, "SELECT 109", timing_optional: true)
    expect(@conn.get_result).to be_nil
    finish_pipeline
  end

  it "does not leave a phantom command when an unprofiled read sends and drains it" do
    @conn.enter_pipeline_mode
    @conn.read_reentry = true
    expect_row(@conn.sync_get_result, 110, nil)
    expect_result_status(@conn.get_result, PG::PGRES_PIPELINE_SYNC)

    start_profiling
    @conn.send_query_params("SELECT 111", [])
    @conn.send_query_params("SELECT 112", [])
    @conn.pipeline_sync
    expect_row(@conn.get_result, 111, "SELECT 111", timing_optional: true)
    expect(@conn.get_result).to be_nil
    expect_row(@conn.get_result, 112, "SELECT 112", timing_optional: true)
    expect(@conn.get_result).to be_nil
    finish_pipeline
  end

  it "does not restore a prepared SQL mapping after a nested reset and prepare" do
    start_profiling
    @conn.prepare_reentry = true
    expect_result_status(@conn.sync_prepare("reused", "SELECT 111"), PG::PGRES_COMMAND_OK)
    @conn.send_query_prepared("reused")
    expect_result_status(@conn.get_last_result, PG::PGRES_TUPLES_OK) do |result|
      expect(result.values).to eq([["112"]])
      timing = result.instance_variable_get(:@miniprofiler_sql_id)
      expect(timing&.[](:formatted_command_string)).not_to eq("SELECT 111")
    end
  end
end

RSpec.shared_examples "async SQL profiling with a pre-existing pipeline" do
  open_pipeline =
    lambda do |conn|
      conn.enter_pipeline_mode
      conn.send_query_params("SELECT 111", [])
    end
  include_context "live PostgreSQL connection", open_pipeline

  it "does not treat a repeated enter as the start of a pipeline with no pending commands" do
    start_profiling
    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 222", [])
    @conn.pipeline_sync

    expect_row(@conn.get_result, 111, nil)
    expect(@conn.get_result).to be_nil
    expect_row(@conn.get_result, 222, "SELECT 222", timing_optional: true)
    expect(@conn.get_result).to be_nil
    finish_pipeline

    @conn.enter_pipeline_mode
    @conn.send_query_params("SELECT 223", [])
    @conn.pipeline_sync
    expect_row(@conn.get_result, 223, "SELECT 223")
    expect(@conn.get_result).to be_nil
    finish_pipeline
  end
end
