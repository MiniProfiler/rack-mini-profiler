# frozen_string_literal: true

require 'stringio'

module Rack
  class MiniProfiler
    module MemoryReport
      LOCK = Mutex.new
      MAX_BYTES = 512 * 1024
      ASYNC_MAX_TOP = 100

      class BoundedStringIO < StringIO
        def write(*args)
          raise IOError, 'Memory report too large' if size + args.sum { |arg| arg.to_s.bytesize } > MAX_BYTES
          super
        end
      end
      private_constant :BoundedStringIO

      def self.available?
        defined?(::MemoryProfiler) && ::MemoryProfiler.respond_to?(:report)
      end

      def self.options(env, async: false)
        params = Rack::Utils.parse_nested_query(env['QUERY_STRING'])
        ignore = params['memory_profiler_ignore_files']
        allow = params['memory_profiler_allow_files']
        return unless ignore.nil? || String === ignore
        return unless Array(allow).all? { |item| String === item }

        # Validate before starting the process-wide tracer.
        Regexp.new(ignore) if ignore
        Regexp.new(Array(allow).join('|')) if allow
        options = { ignore_files: ignore, allow_files: allow }
        if params.key?('memory_profiler_top')
          top = Integer(params['memory_profiler_top'], 10)
          return unless top.positive?
          options[:top] = async ? [top, ASYNC_MAX_TOP].min : top
        end
        options
      rescue ArgumentError, TypeError, RegexpError, RangeError, EncodingError
        nil
      end

      # Both modes share one nonblocking lock: memory_profiler controls GC and
      # allocation tracing for the entire process, not just the calling thread.
      def self.capture(options, async: false, logger: nil)
        locked = LOCK.try_lock
        return unless locked

        phase = :setup
        begin
          report = ::MemoryProfiler.report(options) do
            phase = :app
            begin
              yield
            rescue Exception
              phase = :raised
              raise
            end
            phase = :collect
          end
          phase = :done
          report
        rescue StandardError => e
          raise if !async || phase == :raised
          logger&.warn("MiniProfiler async-profile-memory failed: #{e.class}")
          nil
        ensure
          # The gem stops tracing on exceptions and before collection. Only a
          # non-local exit (e.g. throw) from the block skips both cleanup paths.
          ObjectSpace.trace_object_allocations_stop if phase == :app
          GC.enable if phase == :app || phase == :collect
        end
      ensure
        LOCK.unlock if locked
      end

      def self.format(report, logger: nil)
        io = BoundedStringIO.new(String.new(encoding: Encoding::UTF_8))
        report.pretty_print(io, color_output: false, allocated_strings: 0, retained_strings: 0)
        text = io.string.scrub
        text if valid?(text)
      rescue StandardError => e
        logger&.warn("MiniProfiler memory report formatting failed: #{e.class}")
        nil
      end

      def self.valid?(text)
        String === text && text.bytesize.between?(1, MAX_BYTES) && text.encoding == Encoding::UTF_8 && text.valid_encoding?
      end

      def self.owner(value)
        return unless String === value || Integer === value || Symbol === value

        text = value.to_s
        return unless text.ascii_only? || text.encoding == Encoding::UTF_8
        text if text.valid_encoding? && !text.strip.empty?
      end
    end
  end
end
