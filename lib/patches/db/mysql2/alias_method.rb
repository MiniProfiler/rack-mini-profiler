# frozen_string_literal: true

# The best kind of instrumentation is in the actual db provider, however we don't want to double instrument

class Mysql2::Result
  alias_method :each_without_profiling, :each
  def each(...)
    return each_without_profiling(...) unless defined?(@miniprofiler_sql_id)

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = each_without_profiling(...)
    elapsed_time = SqlPatches.elapsed_time(start)

    @miniprofiler_sql_id.report_reader_duration(elapsed_time)
    result
  end
end

class Mysql2::Client
  alias_method :query_without_profiling, :query
  def query(...)
    return query_without_profiling(...) unless SqlPatches.should_measure?

    start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    result = query_without_profiling(...)
    elapsed_time = SqlPatches.elapsed_time(start)
    mp_record_mysql2_sql(result, elapsed_time, ...)
  end

  private

  def mp_record_mysql2_sql(result, elapsed_time, sql = nil, *, **, &)
    record = ::Rack::MiniProfiler.record_sql(sql, elapsed_time)
    result.instance_variable_set("@miniprofiler_sql_id", record) if result
    result
  end
end
