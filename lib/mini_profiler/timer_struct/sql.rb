# frozen_string_literal: true

require "erb"

module Rack
  class MiniProfiler
    # Timing system for a SQL query
    module TimerStruct
      class Sql < TimerStruct::Base
        # Matches start-anchored path prefix regexes (e.g. Rails' %r{^/?(app|config|lib|test)})
        # that can only match literal path characters before the first ":" separator.
        SAFE_PATH_ATOM = %r{(?:[A-Za-z0-9_/\-]|\\[/.\-_])\??}
        SAFE_PATH_GROUP = /\((?:\?:)?#{SAFE_PATH_ATOM}+(?:\|#{SAFE_PATH_ATOM}+)*\)\??/
        START_ANCHORED_PATH_RE = /\A(?:\^|\\A)(?:#{SAFE_PATH_ATOM}|#{SAFE_PATH_GROUP})+\z/
        # Strict allowlist for path-only ignore prefiltering: prefix-monotonic
        # patterns (no end anchors, word boundaries, lookarounds, possessive
        # quantifiers, backreferences, or ":" separators) so any match on
        # frame.path is guaranteed to also match frame.to_s.
        SAFE_IGNORE_PATH_RE = /\A(?:\^|\\A)?(?:#{SAFE_PATH_ATOM}|#{SAFE_PATH_GROUP})+\z/
        # Bounded per-config cache of path-only prefilter verdicts.
        MAX_PATH_CACHE_SIZE = 4096
        VERDICT_DROP = 0
        VERDICT_DROP_UNLESS_LABEL_NEWLINE = 1
        VERDICT_KEEP_INCLUDES_CHECKED = 2
        VERDICT_FALLBACK = 3

        BacktraceFilterOptions =
          Struct.new(
            :remove_snapshot,
            :includes_snapshot,
            :ignores_snapshot,
            :remove,
            :remove_is_string,
            :includes,
            :path_includes,
            :ignores,
            :include_has_caret,
            :pre_includes,
            :path_safe_ignores,
            :can_prefilter,
            :path_cache,
          )
        private_constant :SAFE_PATH_ATOM,
                         :SAFE_PATH_GROUP,
                         :START_ANCHORED_PATH_RE,
                         :SAFE_IGNORE_PATH_RE,
                         :MAX_PATH_CACHE_SIZE,
                         :VERDICT_DROP,
                         :VERDICT_DROP_UNLESS_LABEL_NEWLINE,
                         :VERDICT_KEEP_INCLUDES_CHECKED,
                         :VERDICT_FALLBACK,
                         :BacktraceFilterOptions

        class << self
          def backtrace_filter_options(config)
            raw_remove = config.backtrace_remove
            raw_includes = config.backtrace_includes
            raw_ignores = config.backtrace_ignores
            cached = @backtrace_filter_cache
            if cached && same_remove?(cached.remove_snapshot, raw_remove) &&
                 same_patterns?(cached.includes_snapshot, raw_includes) &&
                 same_patterns?(cached.ignores_snapshot, raw_ignores)
              return cached
            end

            options, cacheable =
              build_backtrace_filter_options(raw_remove, raw_includes, raw_ignores)
            @backtrace_filter_cache = cacheable ? options : nil
            options
          end

          private

          def same_remove?(snapshot, raw)
            return true if snapshot.equal?(raw)

            if String === snapshot
              String === raw && raw.instance_of?(String) && snapshot == raw &&
                snapshot.encoding == raw.encoding
            elsif Regexp === snapshot
              Regexp === raw && raw.instance_of?(Regexp) && snapshot == raw &&
                snapshot.timeout == raw.timeout
            else
              false
            end
          end

          def same_patterns?(snapshot, raw)
            return true if snapshot.equal?(raw)

            return false unless !snapshot.nil? && Array === raw && raw.instance_of?(Array)
            return false unless snapshot.length == raw.length

            i = 0
            while i < snapshot.length
              a = snapshot[i]
              b = raw[i]
              unless a.equal?(b) ||
                       (Regexp === b && b.instance_of?(Regexp) && a == b && a.timeout == b.timeout)
                return false
              end
              i += 1
            end
            true
          end

          def snapshot_remove(raw)
            if nil.equal?(raw) || (Regexp === raw && raw.instance_of?(Regexp))
              [raw, true]
            elsif String === raw && raw.instance_of?(String)
              [raw.frozen? ? raw : raw.dup.freeze, true]
            else
              [raw, false]
            end
          end

          def snapshot_patterns(raw)
            if nil.equal?(raw)
              [nil, true]
            elsif Array === raw && raw.instance_of?(Array) &&
                  raw.all? { |regex| Regexp === regex && regex.instance_of?(Regexp) }
              [raw.frozen? ? raw : raw.dup.freeze, true]
            else
              [raw, false]
            end
          end

          def build_backtrace_filter_options(raw_remove, raw_includes, raw_ignores)
            remove_snapshot, remove_cacheable = snapshot_remove(raw_remove)
            includes_snapshot, includes_cacheable = snapshot_patterns(raw_includes)
            ignores_snapshot, ignores_cacheable = snapshot_patterns(raw_ignores)

            remove = remove_snapshot
            remove_is_string = String === remove
            if remove_is_string && remove.empty?
              remove = nil
              remove_is_string = false
            end
            includes = includes_snapshot
            ignores = ignores_snapshot
            ignores = nil if Array === ignores && ignores.empty?
            can_strip_path = remove.nil? || (remove_is_string && !remove.include?(":"))
            pre_includes = prefilter_includes?(can_strip_path, includes)
            path_includes = pre_includes ? includes.map { |regex| compile_path_regexp(regex) } : nil
            safe_ignores = prefilter_ignores(can_strip_path, ignores)
            path_safe_ignores =
              safe_ignores ? safe_ignores.map { |regex| compile_path_regexp(regex) } : nil
            include_has_caret =
              pre_includes && includes.any? { |regex| regex.source.start_with?("^") }
            can_prefilter = pre_includes || !path_safe_ignores.nil?

            options =
              BacktraceFilterOptions.new(
                remove_snapshot,
                includes_snapshot,
                ignores_snapshot,
                remove,
                remove_is_string,
                includes,
                path_includes,
                ignores,
                include_has_caret,
                pre_includes,
                path_safe_ignores,
                can_prefilter,
                can_prefilter ? {} : nil,
              )
            [options, remove_cacheable && includes_cacheable && ignores_cacheable]
          end

          def compile_path_regexp(regex)
            source = regex.source
            return regex unless source.start_with?("^")

            # On newline-free paths, \A is equivalent to ^ and avoids Onigmo's line-start scan.
            anchored = ("\\A" + source.byteslice(1..)).force_encoding(regex.encoding)
            timeout = regex.timeout
            if timeout.nil?
              Regexp.new(anchored, regex.options)
            else
              Regexp.new(anchored, regex.options, timeout: timeout)
            end
          end

          def prefilter_includes?(can_strip_path, includes)
            can_strip_path && Array === includes && !includes.empty? &&
              includes.all? { |regex| start_anchored_path_regexp?(regex) }
          end

          def prefilter_ignores(can_strip_path, ignores)
            return nil unless can_strip_path && Array === ignores && !ignores.empty?

            safe = ignores.select { |regex| path_ignore_safe?(regex) }
            safe unless safe.empty?
          end

          def start_anchored_path_regexp?(regex)
            return false unless Regexp === regex && (regex.options & Regexp::EXTENDED) == 0

            source = regex.source
            source.ascii_only? && START_ANCHORED_PATH_RE.match?(source)
          end

          def path_ignore_safe?(regex)
            return false unless Regexp === regex && (regex.options & Regexp::EXTENDED) == 0

            source = regex.source
            source.ascii_only? && SAFE_IGNORE_PATH_RE.match?(source)
          end
        end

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
          unless skip_backtrace
            config = Rack::MiniProfiler.config
            unless duration_ms < config.backtrace_threshold_ms
              if full_backtrace
                stack_trace = format_full_backtrace(Kernel.caller)
              else
                options = self.class.backtrace_filter_options(config)
                backtrace = options.can_prefilter ? Kernel.caller_locations : Kernel.caller
                stack_trace = format_filtered_backtrace(backtrace, options)
              end
            end
          end

          @parent = parent
          @page = page
          start_millis =
            ((Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000).to_i - page[:started]) -
              duration_ms
          super(
            execute_type: 3, # TODO
            formatted_command_string: query ? escape_sql(query) : nil,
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

          self[:formatted_command_string] = escape_sql(query)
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

        # Under Rails, ERB::Util.html_escape returns an ActiveSupport::SafeBuffer
        # (a String subclass). Convert to a plain String so storage fast paths apply.
        def escape_sql(query)
          escaped = ERB::Util.html_escape(query)
          escaped.instance_of?(String) ? escaped : String.new(escaped)
        end

        def add_duration(elapsed_ms)
          self[:duration_milliseconds] += elapsed_ms
          @parent[:sql_timings_duration_milliseconds] += elapsed_ms
          @page[:duration_milliseconds_in_sql] += elapsed_ms
        end

        def format_backtrace(backtrace, full_backtrace)
          return format_full_backtrace(backtrace) if full_backtrace

          format_filtered_backtrace(
            backtrace,
            self.class.backtrace_filter_options(Rack::MiniProfiler.config),
          )
        rescue StandardError
          # An optional backtrace must not prevent the SQL timing from being recorded.
          nil
        end

        def format_full_backtrace(backtrace)
          stack_trace = +""
          backtrace.each { |frame| stack_trace << frame.to_s << "\n" }
          stack_trace
        rescue StandardError
          # An optional backtrace must not prevent the SQL timing from being recorded.
          nil
        end

        def format_filtered_backtrace(backtrace, options)
          remove = options.remove
          remove_is_string = options.remove_is_string
          includes = options.includes
          ignores = options.ignores
          can_prefilter = options.can_prefilter
          path_cache = options.path_cache
          stack_trace = +""

          backtrace.each do |frame|
            includes_checked = false
            if can_prefilter && Thread::Backtrace::Location === frame
              path = frame.path
              if path
                verdict = path_cache[path]
                if verdict.nil?
                  verdict = compute_path_verdict(path, options)
                  path_cache.clear if path_cache.size >= MAX_PATH_CACHE_SIZE
                  path_cache[path] = verdict
                end

                if verdict == VERDICT_DROP
                  next
                elsif verdict == VERDICT_DROP_UNLESS_LABEL_NEWLINE
                  next unless frame.label&.include?("\n")
                elsif verdict == VERDICT_KEEP_INCLUDES_CHECKED
                  includes_checked = true
                end
              end
            end

            line = frame.to_s
            if remove
              line = remove_is_string ? strip_backtrace_prefix(line, remove) : line.gsub(remove, "")
            end
            next if includes && !includes_checked && includes.none? { |regex| regex.match?(line) }
            next if ignores && ignores.any? { |regex| regex.match?(line) }
            stack_trace << line << "\n"
          end
          stack_trace
        rescue StandardError
          # An optional backtrace must not prevent the SQL timing from being recorded.
          nil
        end

        def compute_path_verdict(path, options)
          return VERDICT_FALLBACK if path.include?("\n")

          stripped = options.remove_is_string ? strip_backtrace_prefix(path, options.remove) : path

          if options.pre_includes
            if options.path_includes.any? { |regex| regex.match?(stripped) }
              safe_ignores = options.path_safe_ignores
              if safe_ignores && safe_ignores.any? { |regex| regex.match?(stripped) }
                VERDICT_DROP
              else
                VERDICT_KEEP_INCLUDES_CHECKED
              end
            elsif options.include_has_caret
              VERDICT_DROP_UNLESS_LABEL_NEWLINE
            else
              VERDICT_DROP
            end
          elsif options.path_safe_ignores.any? { |regex| regex.match?(stripped) }
            VERDICT_DROP
          else
            VERDICT_FALLBACK
          end
        end

        def strip_backtrace_prefix(line, remove)
          if line.start_with?(remove)
            line = line.delete_prefix(remove)
            line = line.gsub(remove, "") if line.include?(remove)
          elsif line.include?(remove)
            line = line.gsub(remove, "")
          end
          line
        end
      end
    end
  end
end
