# frozen_string_literal: true

module Rack
  class MiniProfiler
    # Opt in per redis-client instance, not globally: the profiler's own storage
    # client should not contribute to the application's Redis totals.
    module RedisMiddleware
      def call(command, config)
        measure_redis(1) { super }
      end

      def call_pipelined(commands, config)
        measure_redis(commands.length) { super }
      end

      private

      def measure_redis(count)
        context = MiniProfiler.current
        return yield unless count.positive? && context&.measure && context.current_timer

        start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        result = yield
        elapsed = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000
        context.current_timer.add_custom("redis", elapsed, context.page_struct, commands: count)
        result
      end
    end
  end
end
