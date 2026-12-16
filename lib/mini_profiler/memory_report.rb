# frozen_string_literal: true

require "stringio"

module Rack
  class MiniProfiler
    module MemoryReport
      LOCK = Mutex.new
      MAX_BYTES = 512 * 1024
      ASYNC_MAX_TOP = 100
      SYNC_MAX_BYTES = 4 * 1024 * 1024
      SYNC_MAX_TOP = 1000
      MAX_PATTERN_BYTES = 4096

      class ReportTooLarge < IOError
      end

      class BoundedStringIO < StringIO
        def initialize(max_bytes, ...)
          @max_bytes = max_bytes
          super(...)
        end

        def write(*args)
          if size + args.sum { |arg| arg.to_s.bytesize } > @max_bytes
            raise ReportTooLarge, "Memory report too large"
          end
          super.tap do
            # StringIO can transcode non-UTF-8 strings when writing them.
            raise ReportTooLarge, "Memory report too large" if size > @max_bytes
          end
        end
      end
      private_constant :ReportTooLarge, :BoundedStringIO

      def self.available?
        defined?(::MemoryProfiler) && ::MemoryProfiler.respond_to?(:report)
      end

      def self.options(env, async: false)
        params = Rack::Utils.parse_nested_query(env["QUERY_STRING"])
        ignore = params["memory_profiler_ignore_files"]
        allow = params["memory_profiler_allow_files"]
        return unless ignore.nil? || String === ignore
        return unless allow.nil? || String === allow || Array === allow

        allow_patterns = Array(allow)
        return unless allow_patterns.all?(String)

        # Bound the actual patterns, including the separators inserted by the gem.
        bytes = (ignore&.bytesize || 0) + allow_patterns.sum(&:bytesize)
        bytes += allow_patterns.size - 1 unless allow_patterns.empty?
        return if bytes > MAX_PATTERN_BYTES

        # memory_profiler recompiles these strings, so a timeout attached to a
        # Regexp here would not apply when the gem actually matches file paths.
        return if ignore && !linear_pattern?(Regexp.new(ignore))
        return if allow && !linear_pattern?(/#{allow_patterns.join("|")}/)

        options = { ignore_files: ignore, allow_files: allow }
        if params.key?("memory_profiler_top")
          top = Integer(params["memory_profiler_top"], 10)
          return unless top.positive?
          options[:top] = [top, async ? ASYNC_MAX_TOP : SYNC_MAX_TOP].min
        end
        options
        # Rack 2/3 parser errors inherit from TypeError, ArgumentError or RangeError.
      rescue ArgumentError, TypeError, RegexpError, RangeError, EncodingError
        nil
      end

      def self.linear_pattern?(pattern)
        !Regexp.respond_to?(:linear_time?) || Regexp.linear_time?(pattern)
      end
      private_class_method :linear_pattern?

      # Both memory modes share the GC profiler's nonblocking lock: the gem
      # controls GC and allocation tracing for the entire process.
      def self.capture(options, async: false, logger: nil)
        locked = LOCK.try_lock
        return unless locked

        # memory_profiler enables GC on completion even if it started disabled.
        prev_gc_state = GC.disable
        GC.enable unless prev_gc_state
        phase = :setup
        begin
          ::MemoryProfiler.report(options) do
            phase = :app
            begin
              yield
            rescue Exception
              phase = :raised
              raise
            end
            phase = :collect
          end
        rescue StandardError => e
          raise if !async || phase == :raised
          logger&.warn("MiniProfiler async-profile-memory failed: #{e.class}")
          nil
        ensure
          # The gem stops tracing on exceptions and before collection. Only a
          # non-local exit (e.g. throw) from the block skips both cleanup paths.
          ObjectSpace.trace_object_allocations_stop if phase == :app
        end
      ensure
        if locked
          begin
            prev_gc_state ? GC.disable : GC.enable unless prev_gc_state.nil?
          ensure
            LOCK.unlock
          end
        end
      end

      # Keep memory_profiler's default sections (including strings) and format
      # unchanged for interactive reports, but do not return oversized output.
      def self.format_sync(report)
        io = BoundedStringIO.new(SYNC_MAX_BYTES)
        report.pretty_print(io)
        io.string if io.size <= SYNC_MAX_BYTES
      rescue ReportTooLarge
        nil
      end

      def self.format(report, logger: nil)
        io = BoundedStringIO.new(MAX_BYTES, String.new(encoding: Encoding::UTF_8))
        report.pretty_print(io, color_output: false, allocated_strings: 0, retained_strings: 0)
        text = io.string.scrub
        text if valid?(text)
      rescue StandardError => e
        logger&.warn("MiniProfiler memory report formatting failed: #{e.class}")
        nil
      end

      def self.valid?(text)
        String === text && text.bytesize.between?(1, MAX_BYTES) &&
          text.encoding == Encoding::UTF_8 && text.valid_encoding?
      end
    end
  end
end
