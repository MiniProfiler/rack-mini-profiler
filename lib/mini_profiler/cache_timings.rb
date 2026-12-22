# frozen_string_literal: true

module Rack
  class MiniProfiler
    # Records ActiveSupport::Cache notifications as custom timings. Keys are not
    # kept: they can hold user data and profiles can be shared.
    module CacheTimings
      TYPE = "Rails cache"

      # Leaves out cache_generate, which times the app's own fetch block, and
      # cache_fetch_hit, which repeats a cache_read.
      EVENTS =
        %w[
          read
          read_multi
          write
          write_multi
          delete
          delete_multi
          delete_matched
          exist?
          increment
          decrement
        ].map { |operation| "cache_#{operation}.active_support" }.freeze

      def self.record(elapsed_ms, payload)
        current = MiniProfiler.current
        return unless current&.measure && current.current_timer

        if payload.key?(:hit)
          hits = payload[:hit] ? 1 : 0
          misses = 1 - hits
        elsif payload[:hits]
          hits = payload[:hits].size
          misses = [payload[:key].uniq.size - hits, 0].max
          # fetch_multi runs the app's block for missing keys inside this event,
          # so its duration says little about the cache. Count it without a time.
          elapsed_ms = 0 if misses > 0 && payload[:super_operation] == :fetch_multi
        end

        current.current_timer.add_custom(
          TYPE,
          elapsed_ms,
          current.page_struct,
          hits: hits,
          misses: misses,
        )
      end
    end
  end
end
