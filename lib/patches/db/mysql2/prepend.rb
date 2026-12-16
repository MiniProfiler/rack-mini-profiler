# frozen_string_literal: true

class Mysql2::Result
  module MiniProfiler
    def each(...)
      return super unless defined?(@miniprofiler_sql_id)

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = super
      elapsed_time = SqlPatches.elapsed_time(start)

      @miniprofiler_sql_id.report_reader_duration(elapsed_time)
      result
    end
  end

  prepend MiniProfiler
end

class Mysql2::Client
  module MiniProfiler
    def query(...)
      return super unless SqlPatches.should_measure?

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      result = super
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

  prepend MiniProfiler
end
