# frozen_string_literal: true

require_relative "async_tracking"

class PG::Result
  module MiniProfiler
    def values(*args, &blk)
      return super unless defined?(@miniprofiler_sql_id)
      mp_report_sql { super }
    end

    def each(*args, &blk)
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
    def exec(*args, &blk)
      return super unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = super
      elapsed_time = SqlPatches.elapsed_time(start)
      record =
        ::Rack::MiniProfiler.record_sql(
          args[0],
          elapsed_time,
          ::Rack::MiniProfiler.binds_to_params(args[1]),
        )
      result.instance_variable_set("@miniprofiler_sql_id", record) if result

      result
    end

    if Gem::Version.new(PG::VERSION) >= Gem::Version.new("1.1.0")
      def exec_params(*args, &blk)
        return super unless SqlPatches.should_measure?

        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = super
        elapsed_time = SqlPatches.elapsed_time(start)
        record =
          ::Rack::MiniProfiler.record_sql(
            args[0],
            elapsed_time,
            ::Rack::MiniProfiler.binds_to_params(args[1]),
          )
        result.instance_variable_set("@miniprofiler_sql_id", record) if result

        result
      end
    end

    def exec_prepared(*args, &blk)
      return super unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = super
      elapsed_time = SqlPatches.elapsed_time(start)
      mapped = SqlPatches::PgAsyncTracking.mapped_sql(self, args[0])
      record =
        ::Rack::MiniProfiler.record_sql(
          mapped,
          elapsed_time,
          ::Rack::MiniProfiler.binds_to_params(args[1]),
        )
      result.instance_variable_set("@miniprofiler_sql_id", record) if result

      result
    end

    def async_exec(*args, &blk)
      return super unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = super
      elapsed_time = SqlPatches.elapsed_time(start)
      record =
        ::Rack::MiniProfiler.record_sql(
          args[0],
          elapsed_time,
          ::Rack::MiniProfiler.binds_to_params(args[1]),
        )
      result.instance_variable_set("@miniprofiler_sql_id", record) if result

      result
    end
  end

  prepend MiniProfiler
  alias_method :query, :exec
end

SqlPatches::PgAsyncTracking.install(PG::Connection, prepend: true)
