# frozen_string_literal: true

require "erb"

module Rack
  class MiniProfiler
    # Timing system for a SQL query
    module TimerStruct
      class Sql < TimerStruct::Base
        attr_accessor :parent

        def initialize(
          query,
          duration_ms,
          page,
          parent,
          params = nil,
          skip_backtrace = false,
          full_backtrace = false,
          cached = false
        )
          stack_trace = nil
          unless skip_backtrace || duration_ms < Rack::MiniProfiler.config.backtrace_threshold_ms
            stack_trace = format_backtrace(Kernel.caller, full_backtrace)
          end

          @parent = parent
          @page = page
          start_millis =
            ((Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000).to_i - page[:started]) -
              duration_ms
          super(
            execute_type: 3, # TODO
            formatted_command_string: query ? ERB::Util.html_escape(query) : nil,
            stack_trace_snippet: stack_trace,
            start_milliseconds: start_millis,
            duration_milliseconds: duration_ms,
            first_fetch_duration_milliseconds: duration_ms,
            parameters: query ? trim_binds(params) : nil,
            row_count: 0,
            class_name: nil,
            parent_timing_id: nil,
            cached: cached,
            is_duplicate: false,
          )
        end

        def report_reader_duration(elapsed_ms, row_count = nil, class_name = nil)
          return if @reported
          @reported = true
          add_duration(elapsed_ms)
          self[:row_count] = self[:row_count].to_i + row_count if row_count
          self[:class_name] = class_name if class_name
        end

        # Time spent waiting for the results of an asynchronously sent command.
        def add_wait_duration(elapsed_ms, first_fetch:, backtrace: nil, full_backtrace: false)
          add_duration(elapsed_ms)
          self[:first_fetch_duration_milliseconds] += elapsed_ms if first_fetch

          return unless backtrace && self[:stack_trace_snippet].nil?
          return if self[:duration_milliseconds] < Rack::MiniProfiler.config.backtrace_threshold_ms

          self[:stack_trace_snippet] = format_backtrace(backtrace, full_backtrace)
        end

        def update_query(query)
          # Redacted snapshots do not have a query to relabel.
          return if self[:formatted_command_string].nil?

          self[:formatted_command_string] = ERB::Util.html_escape(query)
        end

        def trim_binds(binds)
          max_len = Rack::MiniProfiler.config.max_sql_param_length
          return if binds.nil? || max_len == 0
          return binds.map { |(name, val)| [name, val] } if max_len.nil?
          binds.map do |(name, val)|
            if val.nil? || val == true || val == false || val.kind_of?(Numeric)
              # keep these parameters as is
            elsif val.kind_of?(String)
              val = val[0...max_len] + (max_len < val.length ? "..." : "") if max_len
            else
              val = val.class.name
            end
            if name.kind_of?(String)
              name = name[0...max_len] + (max_len < name.length ? "..." : "") if max_len
            end
            [name, val]
          end
        end

        private

        def add_duration(elapsed_ms)
          self[:duration_milliseconds] += elapsed_ms
          @parent[:sql_timings_duration_milliseconds] += elapsed_ms
          @page[:duration_milliseconds_in_sql] += elapsed_ms
        end

        def format_backtrace(backtrace, full_backtrace)
          config = Rack::MiniProfiler.config
          backtrace.each_with_object("".dup) do |frame, stack_trace|
            line = frame.to_s
            unless full_backtrace
              line = line.gsub(config.backtrace_remove, "") if config.backtrace_remove
              if config.backtrace_includes &&
                   config.backtrace_includes.none? { |regex| line =~ regex }
                next
              end
              if config.backtrace_ignores && config.backtrace_ignores.any? { |regex| line =~ regex }
                next
              end
            end
            stack_trace << line << "\n"
          end
        rescue StandardError
          # An optional backtrace must not prevent the SQL timing from being recorded.
          nil
        end
      end
    end
  end
end
