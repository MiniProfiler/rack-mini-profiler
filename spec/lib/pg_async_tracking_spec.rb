# frozen_string_literal: true

require "spec_helper"
require_relative "../../lib/patches/db/pg/async_tracking"

describe SqlPatches::PgAsyncTracking do
  let(:profiler) { Rack::MiniProfiler }
  let(:driver) do
    Class.new do
      attr_accessor :responses, :send_error, :next_wait

      def enter_pipeline_mode = nil
      def exit_pipeline_mode = nil

      def send_query_params(*)
        raise send_error if send_error
        nil
      end

      def send_prepare(*) = nil
      def send_query_prepared(*) = nil
      def send_close_prepared(*) = nil
      def send_describe_prepared(*) = nil

      def get_result
        response = responses.shift
        response.respond_to?(:call) ? response.call : response
      end
      alias_method :async_get_result, :get_result

      def get_last_result
        response = responses.shift
        raise response if response.is_a?(Exception)
        response
      end

      def discard_results = true
      def reset = nil

      def block(_timeout = nil)
        Process.clock_set(next_wait)
        false
      end
    end
  end
  let(:connection) { driver.new }
  let(:context) { profiler.create_current }
  let(:result_class) { Struct.new(:result_status) }
  let(:query_a) { "SELECT 1" }
  let(:query_b) { "SELECT 2" }

  before do
    unless defined?(PG)
      stub_const("PG", Module.new)
      stub_const("PG::Error", Class.new(StandardError))
      stub_const("PG::UnableToSend", Class.new(PG::Error))
      stub_const("PG::PGRES_COMMAND_OK", 1)
      stub_const("PG::PGRES_TUPLES_OK", 2)
      stub_const("PG::PGRES_COPY_OUT", 3)
      stub_const("PG::PGRES_COPY_IN", 4)
      stub_const("PG::PGRES_FATAL_ERROR", 7)
      stub_const("PG::PGRES_COPY_BOTH", 8)
      stub_const("PG::PGRES_PIPELINE_SYNC", 10)
      stub_const("PG::PGRES_PIPELINE_ABORTED", 11)
    end
    described_class.install(driver, prepend: false)
    Process.clock_set(1.0)
  end

  after do
    profiler.current = nil
    Process.back_to_normal
  end

  def result_sql(result)
    result.instance_variable_get(:@miniprofiler_sql_id)&.[](:formatted_command_string)
  end

  it "does not charge a read to a profiling context that has already ended" do
    original = context
    connection.send_query_params(query_a, [])
    other = profiler.create_current
    connection.responses = [
      -> do
        Process.clock_set(1.1)
        result_class.new(PG::PGRES_TUPLES_OK)
      end,
      nil,
    ]

    expect(result_sql(connection.get_result)).to be_nil
    expect(original.page_struct[:duration_milliseconds_in_sql]).to eq(0)
    expect(other.page_struct[:sql_count]).to eq(0)
    connection.get_result

    connection.send_query_params(query_b, [])
    connection.responses = [result_class.new(PG::PGRES_TUPLES_OK)]
    expect(result_sql(connection.get_last_result)).to eq(query_b)
  end

  it "counts time spent in a driver block that times out without losing the command" do
    timing = context.page_struct
    connection.send_query_params(query_a, [])
    connection.next_wait = 1.05

    expect(connection.block(0.05)).to eq(false)
    expect(timing[:duration_milliseconds_in_sql]).to eq(50)

    connection.responses = [result_class.new(PG::PGRES_TUPLES_OK), nil]
    expect(result_sql(connection.get_result)).to eq(query_a)
    expect(connection.get_result).to be_nil
    expect(timing[:sql_count]).to eq(1)
  end

  it "keeps the same record for a COPY response and its eventual completion" do
    context
    connection.send_query_params("COPY (SELECT 1) TO STDOUT", [])
    connection.responses = [
      result_class.new(PG::PGRES_COPY_OUT),
      result_class.new(PG::PGRES_COMMAND_OK),
    ]

    copy = connection.get_last_result
    completion = connection.get_last_result
    expect(result_sql(copy)).to eq("COPY (SELECT 1) TO STDOUT")
    expect(completion.instance_variable_get(:@miniprofiler_sql_id)).to equal(
      copy.instance_variable_get(:@miniprofiler_sql_id),
    )
  end

  it "leaves later commands queued when a result reader returns a bare nil or a pipeline sync" do
    context
    connection.enter_pipeline_mode
    connection.send_query_params(query_a, [])
    connection.send_query_params(query_b, [])
    first = result_class.new(PG::PGRES_TUPLES_OK)
    second = result_class.new(PG::PGRES_TUPLES_OK)
    connection.responses = [nil, first, nil, result_class.new(PG::PGRES_PIPELINE_SYNC), second, nil]

    expect(connection.async_get_result).to be_nil
    expect(result_sql(connection.get_result)).to eq(query_a)
    expect(connection.get_result).to be_nil
    expect(result_sql(connection.get_result)).to be_nil
    expect(result_sql(connection.get_result)).to eq(query_b)
  end

  it "keeps the first prepared statement mapping after a later parse is aborted" do
    context
    connection.enter_pipeline_mode
    connection.send_prepare("example", query_a)
    connection.send_prepare("example", query_b)
    connection.send_query_prepared("example", [])
    connection.responses = [
      result_class.new(PG::PGRES_COMMAND_OK),
      nil,
      result_class.new(PG::PGRES_PIPELINE_ABORTED),
      nil,
      result_class.new(PG::PGRES_PIPELINE_SYNC),
      result_class.new(PG::PGRES_TUPLES_OK),
      nil,
    ]

    expect(result_sql(connection.get_result)).to eq(query_a)
    expect(connection.get_result).to be_nil
    expect(result_sql(connection.get_result)).to eq(query_b)
    expect(connection.get_result).to be_nil
    expect(result_sql(connection.get_result)).to be_nil
    expect(result_sql(connection.get_result)).to eq(query_a)
  end

  it "does not attach prepared SQL after a close is acknowledged" do
    context
    connection.enter_pipeline_mode
    connection.send_prepare("example", query_a)
    connection.send_close_prepared("example")
    connection.send_query_prepared("example", [])
    connection.responses = [
      result_class.new(PG::PGRES_COMMAND_OK),
      nil,
      result_class.new(PG::PGRES_COMMAND_OK),
      nil,
      result_class.new(PG::PGRES_PIPELINE_ABORTED),
      nil,
    ]

    expect(result_sql(connection.get_result)).to eq(query_a)
    expect(connection.get_result).to be_nil
    expect(result_sql(connection.get_result)).to be_nil
    expect(connection.get_result).to be_nil
    expect(result_sql(connection.get_result)).to eq("example")
  end

  it "drops uncertain attribution when the pipeline queue overflows and recovers on exit" do
    stub_const("SqlPatches::PgAsyncTracking::MAX_PENDING", 2)
    context
    connection.enter_pipeline_mode
    connection.send_describe_prepared("example")
    connection.send_query_params(query_a, [])
    connection.send_query_params(query_b, [])
    connection.responses = [
      result_class.new(PG::PGRES_COMMAND_OK),
      nil,
      result_class.new(PG::PGRES_TUPLES_OK),
      nil,
    ]

    expect(result_sql(connection.get_result)).to be_nil
    expect(connection.get_result).to be_nil
    expect(result_sql(connection.get_result)).to be_nil
    connection.exit_pipeline_mode

    connection.send_query_params(query_b, [])
    connection.responses = [result_class.new(PG::PGRES_TUPLES_OK)]
    expect(result_sql(connection.get_last_result)).to eq(query_b)
  end

  it "does not apply a pipeline wait to SQL durations or a later result reader" do
    page = context.page_struct
    connection.enter_pipeline_mode
    connection.send_query_params(query_a, [])
    connection.next_wait = 1.05
    connection.block(0.05)
    connection.responses = [result_class.new(PG::PGRES_TUPLES_OK), nil]

    result = connection.get_result
    expect(result_sql(result)).to eq(query_a)
    expect(page[:custom_timing_stats]["PostgreSQL pipeline wait"]).to eq(count: 1, duration: 50)
    expect(page[:duration_milliseconds_in_sql]).to eq(0)

    profiler.create_current
    described_class.report_reader_duration(result, 123)
    expect(page[:duration_milliseconds_in_sql]).to eq(0)
  end

  it "clears acknowledged prepared SQL on connection reset" do
    context
    connection.send_prepare("example", query_a)
    connection.responses = [result_class.new(PG::PGRES_COMMAND_OK)]
    connection.get_last_result
    connection.reset
    connection.send_query_prepared("example", [])
    connection.responses = [result_class.new(PG::PGRES_PIPELINE_ABORTED)]

    expect(result_sql(connection.get_last_result)).to eq("example")
  end

  it "bypasses instrumentation for unprofiled sends after reset empties the prepared cache" do
    connection.send_prepare("example", query_a)
    connection.responses = [result_class.new(PG::PGRES_COMMAND_OK)]
    connection.get_last_result
    connection.reset

    expect(described_class).not_to receive(:instrument)
    expect(connection.send_query_params(query_b, [])).to be_nil
  end

  it "preserves existing tracking when pg rejects a second send before enqueueing it" do
    page = context.page_struct
    connection.send_query_params(query_a, [])
    connection.send_error = PG::UnableToSend.new("another command is already in progress")

    expect { connection.send_query_params(query_b, []) }.to raise_error(PG::UnableToSend)
    connection.responses = [
      -> do
        Process.clock_set(1.05)
        result_class.new(PG::PGRES_TUPLES_OK)
      end,
      nil,
    ]

    expect(result_sql(connection.get_result)).to eq(query_a)
    expect(page[:duration_milliseconds_in_sql]).to eq(50)
  end

  it "keeps pipeline boundaries when optional bind inspection fails after a successful send" do
    context
    connection.enter_pipeline_mode
    allow(profiler).to receive(:binds_to_params).and_call_original
    allow(profiler).to receive(:binds_to_params).with([1]).and_raise(
      ArgumentError,
      "cannot inspect this bind",
    )

    connection.send_query_params("SELECT $1::integer", [1])
    connection.send_query_params(query_b, [])
    connection.responses = [
      result_class.new(PG::PGRES_TUPLES_OK),
      nil,
      result_class.new(PG::PGRES_TUPLES_OK),
      nil,
    ]

    expect(result_sql(connection.get_result)).to be_nil
    expect(connection.get_result).to be_nil
    expect(result_sql(connection.get_result)).to eq(query_b)
  end

  it "drops uncertain attribution after an interrupted send" do
    context
    connection.enter_pipeline_mode
    connection.send_query_params(query_a, [])
    connection.send_error = Interrupt.new

    expect { connection.send_query_params(query_b, []) }.to raise_error(Interrupt)
    connection.responses = [result_class.new(PG::PGRES_TUPLES_OK), nil]
    expect(result_sql(connection.get_result)).to be_nil
  end

  [false, true].each do |use_prepend|
    context "fast-path and wrapper behavior (prepend: #{use_prepend})" do
      let(:full_driver) do
        Class.new do
          attr_accessor :responses, :encoding

          def enter_pipeline_mode = nil
          def exit_pipeline_mode = nil
          def reset = nil
          def discard_results = true
          def exec(_sql, *_rest) = :exec_ok
          def exec_params(_sql, _params = nil) = :exec_params_ok
          def exec_prepared(_name, _params = nil) = :exec_prepared_ok
          def send_query(_sql) = nil
          def send_query_params(_sql, _params = nil) = nil
          def send_query_prepared(_name, _params = nil) = nil
          def send_prepare(_name, _sql) = nil
          def send_describe_prepared(_name) = nil

          def client_encoding=(value)
            @encoding = value
          end

          def prepare(_name, _sql)
            result = responses.shift
            block_given? ? yield(result) : result
          end

          def get_result(&block)
            sync_get_result(&block)
          end

          def sync_get_result
            response = responses.shift
            result = response.respond_to?(:call) ? response.call : response
            block_given? && result ? yield(result) : result
          end

          def get_last_result
            response = responses.shift
            response.respond_to?(:call) ? response.call : response
          end
        end
      end
      let(:conn) { full_driver.new }

      before { described_class.install(full_driver, prepend: use_prepend) }

      it "bypasses instrumentation for unprofiled queries when named statements are cached" do
        conn.responses = [result_class.new(PG::PGRES_COMMAND_OK)]
        conn.prepare("a1", query_a)

        expect(conn.instance_variable_get(:@prepare_map)).to eq("a1" => query_a)
        expect(described_class).not_to receive(:instrument)

        expect(conn.exec_prepared("a1", [])).to eq(:exec_prepared_ok)
        expect(conn.exec_params(query_b, [])).to eq(:exec_params_ok)
        expect(conn.exec(query_b)).to eq(:exec_ok)
        expect(conn.discard_results).to eq(true)
        conn.client_encoding = "UTF8"
        expect(conn.encoding).to eq("UTF8")
        expect(conn.send_query_params(query_b, [])).to be_nil
        expect(conn.send_query_prepared("a1", [])).to be_nil
        expect(conn.send_describe_prepared("a1")).to be_nil
      end

      it "clears a cached unnamed prepared statement on unprofiled discard_unnamed and send_sql, then takes fast path" do
        conn.responses = [
          result_class.new(PG::PGRES_COMMAND_OK),
          result_class.new(PG::PGRES_COMMAND_OK),
        ]
        conn.prepare("a1", query_a)
        conn.prepare("", query_b)
        expect(conn.instance_variable_get(:@prepare_map)).to eq("a1" => query_a, "" => query_b)

        instrument_calls = []
        allow(described_class).to receive(:instrument).and_wrap_original do |m, *args, &blk|
          instrument_calls << [args[1], args[2]]
          m.call(*args, &blk)
        end

        # :discard and :send_prepared still bypass even when "" is cached
        expect(conn.exec_prepared("a1", [])).to eq(:exec_prepared_ok)
        expect(conn.send_query_prepared("a1", [])).to be_nil
        expect(instrument_calls).to eq([])

        # :discard_unnamed clears "" while preserving named statement "a1"
        expect(conn.exec_params("SELECT 3", [])).to eq(:exec_params_ok)
        expect(instrument_calls).to eq([%i[exec_params discard_unnamed]])
        expect(conn.instance_variable_get(:@prepare_map)).to eq("a1" => query_a)

        # Subsequent :discard_unnamed takes the fast path
        instrument_calls.clear
        expect(conn.exec_params("SELECT 4", [])).to eq(:exec_params_ok)
        expect(instrument_calls).to eq([])

        # Re-cache "" and verify :send_sql clears it once then takes the fast path
        conn.responses = [result_class.new(PG::PGRES_COMMAND_OK)]
        conn.prepare("", query_b)
        expect(conn.instance_variable_get(:@prepare_map)).to eq("a1" => query_a, "" => query_b)

        instrument_calls.clear
        expect(conn.send_query_params("SELECT 5", [])).to be_nil
        expect(instrument_calls).to eq([%i[send_query_params send_sql]])
        expect(conn.instance_variable_get(:@prepare_map)).to eq("a1" => query_a)

        instrument_calls.clear
        expect(conn.send_query_params("SELECT 6", [])).to be_nil
        expect(instrument_calls).to eq([])
      end

      it "tracks prepare and get_result when blocks are passed and sync_get_result delegates" do
        context
        conn.responses = [result_class.new(PG::PGRES_COMMAND_OK)]
        yielded_prepare = nil
        ret =
          conn.prepare("stmt1", query_a) do |res|
            yielded_prepare = res
            :prep_block
          end
        expect(ret).to eq(:prep_block)
        expect(yielded_prepare.result_status).to eq(PG::PGRES_COMMAND_OK)
        expect(conn.instance_variable_get(:@prepare_map)).to eq("stmt1" => query_a)

        conn.send_query_prepared("stmt1", [])
        conn.responses = [result_class.new(PG::PGRES_TUPLES_OK), nil]
        yielded_result = nil
        got =
          conn.get_result do |res|
            yielded_result = res
            :read_block
          end
        expect(got).to eq(:read_block)
        expect(result_sql(yielded_result)).to eq(query_a)
        expect(conn.get_result).to be_nil
      end

      it "does not mutate instance variables on a frozen connection" do
        context
        conn.responses = [result_class.new(PG::PGRES_TUPLES_OK)]
        conn.freeze
        ivars = conn.instance_variables
        expect(conn.exec_params(query_a, [])).to eq(:exec_params_ok)
        expect(conn.send_query_params(query_a, [])).to be_nil
        expect(conn.instance_variables).to eq(ivars)
      end

      it "supports unprofiled fast-path and pipeline operations inside a non-main Ractor" do
        skip "Ractor not supported" unless defined?(Ractor)

        klass = full_driver
        result_cls = result_class
        status_ok = PG::PGRES_TUPLES_OK
        worker =
          Ractor.new(klass, result_cls, status_ok) do |driver_klass, res_cls, ok|
            c = driver_klass.new
            c.responses = [res_cls.new(ok), nil]
            e1 = c.exec_prepared("a1", [])
            e2 = c.exec_params("SELECT 1", [])
            c.enter_pipeline_mode
            c.send_query_params("SELECT 2", [])
            res = c.get_last_result
            c.exit_pipeline_mode
            [e1, e2, res.result_status]
          end

        out = worker.respond_to?(:value) ? worker.value : worker.take
        expect(out).to eq([:exec_prepared_ok, :exec_params_ok, PG::PGRES_TUPLES_OK])
      end

      it "forwards keyword-only and mixed positional/keyword arguments on fast and slow paths" do
        kw_driver =
          Class.new do
            attr_reader :calls

            def initialize
              @calls = []
            end

            def exec_params(*args, **kwargs)
              @calls << [:exec_params, args, kwargs]
              :ok
            end

            def prepare(name, sql, **kwargs)
              @calls << [:prepare, [name, sql], kwargs]
              Struct.new(:result_status).new(PG::PGRES_COMMAND_OK)
            end

            def send_query_params(*args, **kwargs)
              @calls << [:send_query_params, args, kwargs]
              nil
            end

            def pipeline_status
              PG::PQ_PIPELINE_OFF
            end
          end

        described_class.install(kw_driver, prepend: use_prepend)
        driver = kw_driver.new

        driver.exec_params("SELECT $1", [1], format: 1)
        driver.exec_params(only_kw: true)
        driver.prepare("s1", "SELECT 1", opt: :v)
        context
        driver.send_query_params("SELECT $1", [2], format: 0)

        expect(driver.calls).to eq(
          [
            [:exec_params, ["SELECT $1", [1]], { format: 1 }],
            [:exec_params, [], { only_kw: true }],
            [:prepare, ["s1", "SELECT 1"], { opt: :v }],
            [:send_query_params, ["SELECT $1", [2]], { format: 0 }],
          ],
        )
      end

      it "prevents stale unnamed SQL attribution when an unprofiled send with named cache re-enters prepare('')" do
        reentrant_driver =
          Class.new do
            attr_accessor :responses, :on_send

            def initialize
              @responses = []
            end

            def prepare(_name, _sql)
              @responses.shift
            end

            def send_query(sql)
              @on_send&.call(self, sql)
              nil
            end

            def send_query_prepared(_name, _params = nil)
              nil
            end

            def get_result
              @responses.shift
            end

            def pipeline_status
              PG::PQ_PIPELINE_OFF
            end
          end

        described_class.install(reentrant_driver, prepend: use_prepend)
        driver = reentrant_driver.new
        driver.responses = [result_class.new(PG::PGRES_COMMAND_OK)]
        driver.prepare("a1", query_a)

        # Unprofiled send_query with named statement cached re-enters prepare("") before returning
        driver.responses = [result_class.new(PG::PGRES_COMMAND_OK)]
        driver.on_send = ->(c, _sql) { c.prepare("", query_b) }
        driver.send_query("SELECT 99")
        driver.on_send = nil

        # A subsequent profiled send_query_prepared("") must not receive stale query_b attribution
        context
        driver.send_query_prepared("", [])
        driver.responses = [result_class.new(PG::PGRES_TUPLES_OK), nil]
        res = driver.get_result
        expect(result_sql(res)).to eq("")
        expect(driver.instance_variable_get(:@prepare_map)).to eq("a1" => query_a)
      end

      it "preserves an unnamed statement prepared inside an unprofiled exec result block" do
        block_driver =
          Class.new do
            attr_accessor :responses

            def initialize
              @responses = []
            end

            def exec(_sql)
              res = @responses.shift
              yield(res) if block_given?
              res
            end

            def prepare(_name, _sql)
              @responses.shift
            end

            def send_query_prepared(_name, _params = nil)
              nil
            end

            def get_result
              @responses.shift
            end

            def pipeline_status
              PG::PQ_PIPELINE_OFF
            end
          end

        described_class.install(block_driver, prepend: use_prepend)
        driver = block_driver.new
        driver.responses = [
          result_class.new(PG::PGRES_TUPLES_OK),
          result_class.new(PG::PGRES_COMMAND_OK),
        ]

        driver.exec("SELECT 1") { |_res| driver.prepare("", query_b) }

        # Start profiling: the unnamed statement prepared inside the exec block must stay mapped
        context
        driver.send_query_prepared("", [])
        driver.responses = [result_class.new(PG::PGRES_TUPLES_OK), nil]
        res = driver.get_result
        expect(result_sql(res)).to eq(query_b)
      end
    end
  end
end
