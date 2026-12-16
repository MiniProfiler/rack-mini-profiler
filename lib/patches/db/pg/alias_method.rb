# frozen_string_literal: true

require_relative "async_tracking"

class PG::Result
  SqlPatches::PgAsyncTracking.alias_unprepended_method(self, :each_without_profiling, :each)
  SqlPatches::PgAsyncTracking.alias_unprepended_method(self, :values_without_profiling, :values)

  def values(...)
    return values_without_profiling(...) unless defined?(@miniprofiler_sql_id)
    mp_report_sql { values_without_profiling(...) }
  end

  def each(...)
    return each_without_profiling(...) unless defined?(@miniprofiler_sql_id)
    mp_report_sql { each_without_profiling(...) }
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

  def exec(...)
    return exec_without_profiling(...) unless SqlPatches.should_measure?

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = exec_without_profiling(...)
    elapsed_time = SqlPatches.elapsed_time(start)
    mp_record_sql(result, elapsed_time, ...)
  end

  if Gem::Version.new(PG::VERSION) >= Gem::Version.new("1.1.0")
    def exec_params(...)
      return exec_params_without_profiling(...) unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = exec_params_without_profiling(...)
      elapsed_time = SqlPatches.elapsed_time(start)
      mp_record_sql(result, elapsed_time, ...)
    end
  end

  def exec_prepared(...)
    return exec_prepared_without_profiling(...) unless SqlPatches.should_measure?

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = exec_prepared_without_profiling(...)
    elapsed_time = SqlPatches.elapsed_time(start)
    mp_record_prepared_sql(result, elapsed_time, ...)
  end

  def async_exec(...)
    return async_exec_without_profiling(...) unless SqlPatches.should_measure?

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = exec_without_profiling(...)
    elapsed_time = SqlPatches.elapsed_time(start)
    mp_record_sql(result, elapsed_time, ...)
  end

  SqlPatches::PgAsyncTracking.alias_unprepended_method(self, :query, :exec)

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

SqlPatches::PgAsyncTracking.install(PG::Connection, prepend: false)
