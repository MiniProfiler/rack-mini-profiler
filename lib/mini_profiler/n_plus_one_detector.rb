# frozen_string_literal: true

module Rack
  class MiniProfiler
    # Browser hints only. References point into each timer's original SQL array,
    # not a time-sorted list or the (potentially shared) parent_timing_id field.
    class NPlusOneDetector
      THRESHOLD = 5
      MAX_EVENTS = 2_000
      MAX_BYTES = 2 * 1024 * 1024
      MAX_FIELD_BYTES = 32 * 1024
      MAX_DEPTH = 128

      def self.detect(page)
        count = page[:sql_count]
        return if count && count - page[:cached_sql_count].to_i < THRESHOLD

        require "mini_profiler/agent/analysis"
        new.detect(page[:root])
      rescue StandardError
        # Optional analysis must never prevent viewing a recording.
        nil
      end

      def detect(root)
        @groups = {}
        @shapes =
          Hash.new do |cache, text|
            cache[text] = Agent::SqlShape.parse(
              Agent::Analysis.decode_sql(text),
              only: "SELECT",
            )&.key
          end
        @first_frames =
          Hash.new { |cache, trace| cache[trace] = Agent::Analysis.frames(trace, limit: 1).first }
        @remaining = MAX_EVENTS
        @bytes = MAX_BYTES
        # Omit hints rather than report incomplete groups on large recordings.
        catch(:limit) do
          visit(root, [])
          @groups.values.filter_map { |queries| { queries: queries } if queries.size >= THRESHOLD }
        end
      end

      private

      def visit(timer, path)
        throw :limit if path.size >= MAX_DEPTH
        queries = timer[:sql_timings] || []
        @remaining -= 1 + queries.size
        throw :limit if @remaining < 0

        queries.each_with_index do |sql, index|
          next if sql[:cached] || sql[:pipelined] || !sql[:formatted_command_string] || !timer[:id]

          shape = @shapes[field(sql[:formatted_command_string])]
          next unless shape

          trace = field(sql[:stack_trace_snippet])
          frame = @first_frames[trace] if trace
          (@groups[[shape, frame || path]] ||= []) << [field(timer[:id]), index]
        end
        timer[:children]&.each { |child| visit(child, path + [field(child[:name])]) }
      end

      def field(value)
        return unless value

        @bytes -= value.bytesize
        throw :limit if @bytes < 0 || value.bytesize > MAX_FIELD_BYTES
        value
      end
    end
  end
end
