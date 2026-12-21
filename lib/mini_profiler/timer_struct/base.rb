# frozen_string_literal: true

require "json"

module Rack
  class MiniProfiler
    module TimerStruct
      # A base class for timing structures
      class Base
        def initialize(attrs = {})
          @attributes = attrs
        end

        def attributes
          @attributes ||= {}
        end

        def [](name)
          attributes[name]
        end

        def []=(name, val)
          attributes[name] = val
        end

        UNSET = Object.new.freeze
        private_constant :UNSET

        def to_json(state = UNSET)
          if state.equal?(UNSET)
            # this does could take in an option hash, but the only interesting there is max_nesting.
            #   if this becomes an option we could increase
            ::JSON.generate(@attributes, max_nesting: 100)
          else
            @attributes.to_json(state)
          end
        end

        def as_json(options = nil)
          @attributes.as_json(options)
        end

        private

        # Keep microseconds: whole milliseconds put fast queries out of order
        # and made some appear to start before the request.
        def elapsed_milliseconds(page, now = Process.clock_gettime(Process::CLOCK_MONOTONIC))
          (now * 1000 - page[:started]).round(3)
        end
      end
    end
  end
end
