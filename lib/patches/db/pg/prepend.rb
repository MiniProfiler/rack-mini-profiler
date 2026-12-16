# frozen_string_literal: true

require_relative "async_tracking"

class PG::Result
  module MiniProfiler
    def values(...)
      return super unless defined?(@miniprofiler_sql_id)
      mp_report_sql { super }
    end

    def each(...)
      return super unless defined?(@miniprofiler_sql_id)
      mp_report_sql { super }
    end

    def mp_report_sql(&block)
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = yield
      elapsed_time = SqlPatches.elapsed_time(start)
      SqlPatches::PgAsyncTracking.report_reader_duration(self, elapsed_time)
      result
    end
  end

  prepend MiniProfiler
end

class PG::Connection
  module MiniProfiler
    def exec(...)
      return super unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = super
      elapsed_time = SqlPatches.elapsed_time(start)
      mp_record_sql(result, elapsed_time, ...)
    end

    if Gem::Version.new(PG::VERSION) >= Gem::Version.new("1.1.0")
      def exec_params(...)
        return super unless SqlPatches.should_measure?

        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = super
        elapsed_time = SqlPatches.elapsed_time(start)
        mp_record_sql(result, elapsed_time, ...)
      end
    end

    def exec_prepared(...)
      return super unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = super
      elapsed_time = SqlPatches.elapsed_time(start)
      mp_record_prepared_sql(result, elapsed_time, ...)
    end

    def async_exec(...)
      return super unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = super
      elapsed_time = SqlPatches.elapsed_time(start)
      mp_record_sql(result, elapsed_time, ...)
    end

    private

    def mp_record_sql(result, elapsed_time, sql = nil, binds = nil, *, **, &)
      record =
        ::Rack::MiniProfiler.record_sql(
          sql,
          elapsed_time,
          ::Rack::MiniProfiler.binds_to_params(binds),
        )
      result.instance_variable_set("@miniprofiler_sql_id", record) if result
      result
    end

    def mp_record_prepared_sql(result, elapsed_time, name = nil, binds = nil, *, **, &)
      mapped = SqlPatches::PgAsyncTracking.mapped_sql(self, name)
      record =
        ::Rack::MiniProfiler.record_sql(
          mapped,
          elapsed_time,
          ::Rack::MiniProfiler.binds_to_params(binds),
        )
      result.instance_variable_set("@miniprofiler_sql_id", record) if result
      result
    end
  end

  prepend MiniProfiler
  alias_method :query, :exec
end

SqlPatches::PgAsyncTracking.install(PG::Connection, prepend: true)
