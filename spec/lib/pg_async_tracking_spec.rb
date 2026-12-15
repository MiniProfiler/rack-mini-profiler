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
end
