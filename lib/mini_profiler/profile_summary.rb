# frozen_string_literal: true

module Rack
  class MiniProfiler
    ProfileSummary =
      Data.define(
        :id,
        :name,
        :request_method,
        :status,
        :duration_ms,
        :sql_count,
        :sql_duration_ms,
      ) do
        def self.from_page(page)
          # Copy the strings so the callback can't change the page or the Rack env.
          new(
            id: page[:id].dup.freeze,
            name: page[:request_path].dup.freeze,
            request_method: page[:request_method].dup.freeze,
            status: page[:response_status],
            duration_ms: page.duration_ms,
            sql_count: page[:sql_count],
            sql_duration_ms: page.duration_ms_in_sql,
          )
        end
      end
  end
end
