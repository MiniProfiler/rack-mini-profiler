# frozen_string_literal: true

module Rack
  class MiniProfiler
    module TimerStruct
      # TimerStruct::Page
      #   Root: TimerStruct::Request
      #     :has_many TimerStruct::Request children
      #     :has_many TimerStruct::Sql children
      #     :has_many TimerStruct::Custom children
      class Page < TimerStruct::Base
        STORAGE_MAX_NESTING = 1000

        class << self
          def owner(value)
            return unless String === value || Integer === value || Symbol === value

            text = value.to_s
            return unless text.ascii_only? || text.encoding == Encoding::UTF_8
            text if text.valid_encoding? && !text.strip.empty?
          end

          def from_hash(hash)
            attrs = restore_attributes(hash)
            attrs[:custom_timing_names] = [] if attrs.key?(:custom_timing_names)
            attrs.delete(:started_formatted)
            attrs[:duration_milliseconds] = 0 if attrs.key?(:duration_milliseconds)
            restore_page(attrs)
          end

          # Cached pages keep the timing tree as hashes, without the live timers' back-references.
          def from_storage_json(raw)
            return unless String === raw

            raw = raw.dup.force_encoding(Encoding::UTF_8) unless raw.encoding == Encoding::UTF_8
            return unless raw.valid_encoding?

            hash = ::JSON.parse(raw, max_nesting: STORAGE_MAX_NESTING)
            return unless storage_page?(hash)

            restore_page(restore_attributes(hash))
          rescue ::JSON::ParserError, EncodingError
            nil
          end

          private

          def storage_page?(hash)
            unless Hash === hash && String === hash["id"] && Integer === hash["started_at"] &&
                     Hash === hash["custom_timing_stats"] && Hash === hash["root"]
              return false
            end

            path = hash["request_path"]
            return false unless path.nil? || String === path
            return false if path.nil? && hash["flamegraph"]

            duration = hash["root"]["duration_milliseconds"]
            Integer === duration || (Float === duration && duration.finite?)
          end

          def restore_page(attrs)
            page = allocate
            page.instance_variable_set(:@attributes, attrs)
            page
          end

          def restore_attributes(hash)
            attrs = symbolize_keys(hash)
            attrs[:root] = restore_request(attrs[:root]) if Hash === attrs[:root]
            attrs[:client_timings] = symbolize_keys(attrs[:client_timings]) if Hash ===
              attrs[:client_timings]
            restore_timing_stats(attrs)
            attrs
          end

          def restore_request(hash)
            return hash unless Hash === hash

            request = symbolize_keys(hash)
            if Array === request[:children]
              request[:children] = request[:children].map { |child| restore_request(child) }
            end
            if Array === request[:sql_timings]
              request[:sql_timings] = request[:sql_timings].map { |timing| symbolize_keys(timing) }
            end
            if Hash === request[:custom_timings]
              request[:custom_timings] = request[:custom_timings].transform_values do |timings|
                Array === timings ? timings.map { |timing| symbolize_keys(timing) } : timings
              end
            end
            restore_timing_stats(request)
            request
          end

          def restore_timing_stats(attrs)
            if Hash === attrs[:custom_timing_stats]
              attrs[:custom_timing_stats] = attrs[:custom_timing_stats].transform_values do |stats|
                symbolize_keys(stats)
              end
            end
          end

          def symbolize_keys(hash)
            return hash unless Hash === hash

            hash.transform_keys { |key| String === key ? key.to_sym : key }
          end
        end

        attr_reader :attributes

        def initialize(env)
          timer_id = MiniProfiler.generate_id
          started_at = (Time.now.to_f * 1000).to_i
          started = (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000).to_i
          machine_name = env_string(env, "SERVER_NAME")
          page_name = page_name(env)
          super(
            id: timer_id,
            name: page_name,
            started: started,
            started_at: started_at,
            machine_name: machine_name,
            level: 0,
            user: "unknown user",
            has_user_viewed: false,
            client_timings: nil,
            duration_milliseconds: 0,
            has_trivial_timings: true,
            has_all_trivial_timings: false,
            trivial_duration_threshold_milliseconds: 2,
            head: nil,
            sql_count: 0,
            cached_sql_count: 0,
            db_round_trips: 0,
            duration_milliseconds_in_sql: 0,
            has_sql_timings: true,
            has_duplicate_sql_timings: false,
            executed_readers: 0,
            executed_scalars: 0,
            executed_non_queries: 0,
            custom_timing_names: [],
            custom_timing_stats: {
            },
            custom_fields: {
            },
            has_flamegraph: false,
            flamegraph: nil,
          )
          self[:request_method] = env_string(env, "REQUEST_METHOD")
          self[:request_path] = env_string(env, "PATH_INFO")
          name =
            "#{self[:request_method]} http://#{machine_name}:#{env_string(env, "SERVER_PORT")}#{env_string(env, "SCRIPT_NAME")}#{page_name}"
          self[:root] = TimerStruct::Request.createRoot(name, self)
        end

        def name
          @attributes[:name]
        end

        def page_name(env)
          path = env_string(env, "PATH_INFO")
          query = env_string(env, "QUERY_STRING")
          query && query != "" ? "#{path}?#{query}" : path
        end

        def duration_ms
          @attributes[:root][:duration_milliseconds]
        end

        def duration_ms_in_sql
          @attributes[:duration_milliseconds_in_sql]
        end

        def root
          @attributes[:root]
        end

        # Use the same conversions as storage so a re-save produces the same index entry.
        def flamegraph_summary
          path = storage_string(self[:request_path].to_s)
          duration = storage_number(duration_ms) if Numeric === duration_ms
          {
            id: self[:id],
            method: storage_string(self[:request_method].to_s),
            path: path.empty? ? "/" : path,
            started_at: self[:started_at],
            duration: duration || 0.0,
          }
        end

        def to_storage_json
          attrs = storage_value(@attributes, {}.compare_by_identity)
          root = attrs["root"]
          root["duration_milliseconds"] = 0 unless Numeric === root["duration_milliseconds"]
          attrs["request_path"] = "" if attrs["flamegraph"] && attrs["request_path"].nil?
          # Never restore a scrubbed or stringified identity as a different owner.
          attrs["user"] = nil unless Page.owner(self[:user])
          ::JSON.generate(attrs, max_nesting: STORAGE_MAX_NESTING)
        end

        def attributes_to_serialize
          @attributes.keys - %i[flamegraph memory_report]
        end

        def to_json(*a)
          generate_json
        end

        def to_browser_json
          require "mini_profiler/n_plus_one_detector"
          generate_json(NPlusOneDetector.detect(self))
        end

        def as_json(options = nil)
          super(options).slice(*attributes_to_serialize.map(&:to_s)).merge!(extra_json.as_json)
        end

        def extra_json
          {
            started_formatted: "/Date(%d)/" % @attributes[:started_at],
            duration_milliseconds: @attributes[:root][:duration_milliseconds],
            custom_timing_names: @attributes[:custom_timing_stats].keys.sort,
          }
        end

        private

        def generate_json(candidates = nil)
          data = @attributes.slice(*attributes_to_serialize).merge(extra_json)
          data[:n_plus_one] = candidates unless candidates.nil? || candidates.empty?
          ::JSON.generate(data, max_nesting: STORAGE_MAX_NESTING)
        rescue ::JSON::GeneratorError
          # App-supplied strings (custom fields, SQL, step names) may still hold invalid bytes.
          ::JSON.generate(
            storage_value(data, {}.compare_by_identity),
            max_nesting: STORAGE_MAX_NESTING,
          )
        end

        # Request-derived env strings can carry raw, invalid bytes from unauthenticated clients.
        def env_string(env, key)
          env[key] && storage_string(env[key].to_s)
        end

        def storage_value(value, ancestors)
          case value
          when TimerStruct::Base, Hash, Array
            storage_container(value, ancestors)
          when Integer, TrueClass, FalseClass, NilClass
            value
          when Numeric
            storage_number(value)
          else
            storage_string(value.to_s)
          end
        end

        def storage_container(value, ancestors)
          return if ancestors.key?(value)

          ancestors[value] = true
          begin
            case value
            when TimerStruct::Base
              storage_value(value.attributes, ancestors)
            when Hash
              value.each_with_object({}) do |(key, item), hash|
                hash[storage_string(key.to_s)] = storage_value(item, ancestors)
              end
            when Array
              value.map { |item| storage_value(item, ancestors) }
            end
          ensure
            ancestors.delete(value)
          end
        end

        def storage_number(value)
          number = value.to_f
          number if number.finite?
        rescue RangeError
          nil
        end

        def storage_string(string)
          if string.encoding == Encoding::UTF_8
            return string.valid_encoding? ? string : string.scrub
          end
          if string.encoding == Encoding::BINARY
            return string.dup.force_encoding(Encoding::UTF_8).scrub
          end

          string.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
        rescue Encoding::ConverterNotFoundError
          string.dup.force_encoding(Encoding::UTF_8).scrub
        end
      end
    end
  end
end
