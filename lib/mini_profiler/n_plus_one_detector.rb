# frozen_string_literal: true

module Rack
  class MiniProfiler
    # Browser and Markdown hints reference each timer's original SQL array,
    # not a time-sorted list or the (potentially shared) parent_timing_id field.
    class NPlusOneDetector
      THRESHOLD = 5
      MAX_EVENTS = 2_000
      MAX_BYTES = 2 * 1024 * 1024
      MAX_FIELD_BYTES = 32 * 1024
      MAX_DEPTH = 128

      def self.detect(page, parsed_shapes: nil)
        count = page[:sql_count]
        return if count && count - page[:cached_sql_count].to_i < THRESHOLD

        require "mini_profiler/agent/analysis"
        new.detect(page[:root], parsed_shapes: parsed_shapes)
      rescue StandardError
        # Optional analysis must never prevent viewing a recording.
        nil
      end

      def detect(root, parsed_shapes: nil)
        @groups = {}
        @group_list = []
        @shapes =
          Hash.new do |cache, text|
            # Markdown needs full shapes later. Reuse parsed SELECTs there,
            # but keep the browser's faster key-only path.
            sql = Agent::Analysis.decode_sql(text)
            if parsed_shapes
              shape = Agent::SqlShape.parse(sql, only: "SELECT")
              parsed_shapes[sql] = shape if shape
              cache[text] = shape&.key
            else
              cache[text] = Agent::SqlShape.key(sql, only: "SELECT")
            end
          end
        @first_frames =
          Hash.new { |cache, trace| cache[trace] = Agent::Analysis.first_frame(trace) }
        @remaining = MAX_EVENTS
        @bytes = MAX_BYTES
        # Omit hints rather than report incomplete groups on large recordings.
        catch(:limit) do
          visit(root, [])
          @group_list.filter_map { |queries| { queries: queries } if queries.size >= THRESHOLD }
        end
      end

      private

      def visit(timer, path)
        throw :limit if path.size >= MAX_DEPTH
        timer_attrs =
          if Hash === timer
            timer
          elsif timer.respond_to?(:attributes)
            timer.attributes
          else
            timer
          end
        queries = timer_attrs[:sql_timings]
        if queries
          qsize = queries.size
          @remaining -= 1 + qsize
          throw :limit if @remaining < 0

          if qsize > 0 && (timer_id = timer_attrs[:id])
            index = 0
            while index < qsize
              sql = queries[index]
              attrs =
                if Hash === sql
                  sql
                elsif sql.respond_to?(:attributes)
                  sql.attributes
                else
                  sql
                end
              if !attrs[:cached] && !attrs[:pipelined] &&
                   (command = attrs[:formatted_command_string])
                shape = @shapes[field(command)]
                if shape
                  trace = field(attrs[:stack_trace_snippet])
                  site = trace ? (@first_frames[trace] || path) : path
                  by_site = (@groups[shape] ||= {})
                  group = by_site[site]
                  unless group
                    group = []
                    by_site[site] = group
                    @group_list << group
                  end
                  group << [field(timer_id), index]
                end
              end
              index += 1
            end
          end
        else
          @remaining -= 1
          throw :limit if @remaining < 0
        end
        timer_attrs[:children]&.each { |child| visit(child, path + [field(child[:name])]) }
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
