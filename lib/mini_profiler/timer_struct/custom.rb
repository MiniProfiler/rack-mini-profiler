# frozen_string_literal: true

module Rack
  class MiniProfiler
    module TimerStruct
      # Timing system for a custom timers such as cache, redis, RPC, external API
      # calls, etc.
      class Custom < TimerStruct::Base
        attr_accessor :parent
        def initialize(type, duration_ms, page, parent)
          @parent = parent
          @page = page
          @type = type
          start_millis = elapsed_milliseconds(page) - duration_ms
          super(
            type: type,
            start_milliseconds: start_millis,
            duration_milliseconds: duration_ms,
            parent_timing_id: nil,
          )
        end
      end
    end
  end
end
