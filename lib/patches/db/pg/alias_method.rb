# frozen_string_literal: true

require_relative "async_tracking"

class PG::Result
  SqlPatches::PgAsyncTracking.alias_unprepended_method(self, :each_without_profiling, :each)
  SqlPatches::PgAsyncTracking.alias_unprepended_method(self, :values_without_profiling, :values)

  def values(*args, &blk)
    return values_without_profiling(*args, &blk) unless defined?(@miniprofiler_sql_id)
    mp_report_sql { values_without_profiling(*args, &blk) }
  end

  def each(*args, &blk)
    return each_without_profiling(*args, &blk) unless defined?(@miniprofiler_sql_id)
    mp_report_sql { each_without_profiling(*args, &blk) }
  end

  def mp_report_sql(&block)
    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = yield
    elapsed_time = SqlPatches.elapsed_time(start)
    SqlPatches::PgAsyncTracking.report_reader_duration(self, elapsed_time)
    result
  end
end

class PG::Connection
  %i[exec async_exec exec_prepared].each do |name|
    SqlPatches::PgAsyncTracking.alias_unprepended_method(self, :"#{name}_without_profiling", name)
  end

  if Gem::Version.new(PG::VERSION) >= Gem::Version.new("1.1.0")
    SqlPatches::PgAsyncTracking.alias_unprepended_method(
      self,
      :exec_params_without_profiling,
      :exec_params,
    )
  end

  def exec(*args, &blk)
    return exec_without_profiling(*args, &blk) unless SqlPatches.should_measure?

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = exec_without_profiling(*args, &blk)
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
      return exec_params_without_profiling(*args, &blk) unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = exec_params_without_profiling(*args, &blk)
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
    return exec_prepared_without_profiling(*args, &blk) unless SqlPatches.should_measure?

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = exec_prepared_without_profiling(*args, &blk)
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
    return async_exec_without_profiling(*args, &blk) unless SqlPatches.should_measure?

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = exec_without_profiling(*args, &blk)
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

  SqlPatches::PgAsyncTracking.alias_unprepended_method(self, :query, :exec)
end

SqlPatches::PgAsyncTracking.install(PG::Connection, prepend: false)
