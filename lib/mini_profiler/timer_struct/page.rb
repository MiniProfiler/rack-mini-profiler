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
        UTF_8 = Encoding::UTF_8
        KNOWN_STORAGE_SYMBOLS =
          %i[
            id
            name
            started
            started_at
            machine_name
            level
            user
            has_user_viewed
            client_timings
            duration_milliseconds
            has_trivial_timings
            has_all_trivial_timings
            trivial_duration_threshold_milliseconds
            head
            sql_count
            cached_sql_count
            db_round_trips
            duration_milliseconds_in_sql
            has_sql_timings
            has_duplicate_sql_timings
            executed_readers
            executed_scalars
            executed_non_queries
            custom_timing_names
            custom_timing_stats
            custom_fields
            has_flamegraph
            flamegraph
            request_method
            request_path
            root
            has_memory_report
            memory_report
            duration_without_children_milliseconds
            start_milliseconds
            parent_timing_id
            children
            has_children
            key_values
            sql_timings
            sql_timings_duration_milliseconds
            is_trivial
            is_root
            depth
            custom_timings
            execute_type
            formatted_command_string
            stack_trace_snippet
            first_fetch_duration_milliseconds
            parameters
            row_count
            class_name
            cached
            is_duplicate
            type
            commands
            count
            duration
            round_trips
            hits
            misses
            redirect_count
            timings
          ].each_with_object({}.compare_by_identity) { |sym, map| map[sym] = true }.freeze
        STORAGE_STRING_TO_SYMBOL =
          KNOWN_STORAGE_SYMBOLS.keys.each_with_object({}) { |sym, map| map[sym.name] = sym }.freeze
        private_constant :UTF_8, :KNOWN_STORAGE_SYMBOLS, :STORAGE_STRING_TO_SYMBOL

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

            restore_page(restore_attributes!(hash))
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

          def restore_attributes!(hash)
            attrs = symbolize_storage_keys(hash)
            attrs[:root] = restore_request!(attrs[:root]) if Hash === attrs[:root]
            attrs[:client_timings] = symbolize_storage_keys(attrs[:client_timings]) if Hash ===
              attrs[:client_timings]
            restore_timing_stats!(attrs)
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

          def restore_request!(hash)
            return hash unless Hash === hash

            request = symbolize_storage_keys(hash)
            if Array === request[:children]
              request[:children].map! { |child| restore_request!(child) }
            end
            if Array === request[:sql_timings]
              request[:sql_timings].map! { |timing| symbolize_storage_keys(timing) }
            end
            if Hash === request[:custom_timings] && !request[:custom_timings].empty?
              request[:custom_timings].each_value do |timings|
                timings.map! { |timing| symbolize_storage_keys(timing) } if Array === timings
              end
            end
            restore_timing_stats!(request)
            request
          end

          def restore_timing_stats(attrs)
            if Hash === attrs[:custom_timing_stats]
              attrs[:custom_timing_stats] = attrs[:custom_timing_stats].transform_values do |stats|
                symbolize_keys(stats)
              end
            end
          end

          def restore_timing_stats!(attrs)
            if Hash === attrs[:custom_timing_stats] && !attrs[:custom_timing_stats].empty?
              attrs[:custom_timing_stats].transform_values! do |stats|
                symbolize_storage_keys(stats)
              end
            end
          end

          def symbolize_keys(hash)
            return hash unless Hash === hash

            hash.transform_keys(STORAGE_STRING_TO_SYMBOL) do |key|
              String === key ? key.to_sym : key
            end
          end

          def symbolize_storage_keys(hash)
            return hash unless Hash === hash

            hash.transform_keys(STORAGE_STRING_TO_SYMBOL) { |key| key.to_sym }
          end
        end

        attr_reader :attributes

        def initialize(env)
          timer_id = MiniProfiler.generate_id
          started_at = (Time.now.to_f * 1000).to_i
          started = (Process.clock_gettime(Process::CLOCK_MONOTONIC) * 1000).round(3)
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
          if fast_storage_json?
            begin
              return ::JSON.generate(@attributes, max_nesting: STORAGE_MAX_NESTING)
            rescue ::JSON::JSONError, EncodingError
              # Fall back to sanitizing invalid encodings, non-finite floats, or cycles.
            end
          end

          ancestors = {}.compare_by_identity
          ancestors[self] = true
          attrs = storage_value(@attributes, ancestors)
          root = attrs["root"]
          root["duration_milliseconds"] = 0 unless Numeric === root["duration_milliseconds"]
          attrs["request_path"] = "" if attrs["flamegraph"] && attrs["request_path"].nil?
          # Always derive the stored owner from the canonical :user attribute so a
          # conflicting "user" string key or scrubbed value cannot spoof ownership.
          user = self[:user]
          attrs["user"] = Page.owner(user) ? storage_value(user, {}.compare_by_identity) : nil
          ::JSON.generate(attrs, max_nesting: STORAGE_MAX_NESTING)
        end

        def attributes_to_serialize
          @attributes.keys - %i[flamegraph memory_report]
        end

        def to_json(*a)
          if a.empty?
            generate_json
          else
            seen = Thread.current[:mp_page_json_seen]
            return "null" if seen&.key?(self)

            with_json_seen do
              data = @attributes.slice(*attributes_to_serialize).merge(extra_json)
              begin
                data.to_json(*a)
              rescue ::JSON::JSONError, EncodingError
                sanitize_for_json(data).to_json(*a)
              end
            end
          end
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

        # Validate the entire graph without allocating before taking the direct
        # JSON.generate path. Any non-standard object, non-finite float,
        # Rational, BigDecimal, mixed key types, invalid encoding, custom timer
        # subclass, nested Page, or cycle falls back to storage_value.
        def fast_storage_json?
          return false unless @attributes.instance_of?(Hash)

          user = @attributes[:user]
          unless user.nil?
            return false unless user.instance_of?(String) || Integer === user || Symbol === user
            return false unless Page.owner(user)
          end
          return false unless @attributes.key?(:user)
          return false if @attributes[:flamegraph] && @attributes[:request_path].nil?

          root = @attributes[:root]
          return false unless trusted_timer_struct?(root) || root.instance_of?(Hash)
          return false unless finite_storage_number?(root[:duration_milliseconds])

          fast_storage_hash?(@attributes, 0, true)
        end

        def trusted_timer_struct?(value)
          value.instance_of?(TimerStruct::Sql) || value.instance_of?(TimerStruct::Request) ||
            value.instance_of?(TimerStruct::Custom) || value.instance_of?(TimerStruct::Client)
        end

        def finite_storage_number?(value)
          Integer === value || (Float === value && value.finite?)
        end

        def fast_storage_value?(value, depth)
          return false if depth > STORAGE_MAX_NESTING

          if Integer === value || nil.equal?(value) || false.equal?(value) || true.equal?(value)
            true
          elsif String === value
            utf8_storage_string?(value)
          elsif Float === value
            value.finite?
          elsif TimerStruct::Base === value
            trusted_timer_struct?(value) && fast_storage_hash?(value.attributes, depth + 1, true)
          elsif Array === value
            value.instance_of?(Array) && fast_storage_array?(value, depth + 1)
          elsif Hash === value
            value.instance_of?(Hash) && fast_storage_hash?(value, depth + 1, false)
          elsif Symbol === value
            KNOWN_STORAGE_SYMBOLS[value] || utf8_storage_symbol?(value)
          else
            false
          end
        end

        def fast_storage_hash?(hash, depth, symbols_only = false)
          return false unless Hash === hash && hash.instance_of?(Hash)
          return true if hash.empty?

          next_depth = depth + 1
          return false if next_depth > STORAGE_MAX_NESTING

          if symbols_only
            hash.each do |key, value|
              unless KNOWN_STORAGE_SYMBOLS[key]
                return false unless Symbol === key && utf8_storage_symbol?(key)
              end

              return false unless fast_storage_value?(value, next_depth)
            end
            return true
          end

          key_kind = nil
          hash.each do |key, value|
            if KNOWN_STORAGE_SYMBOLS[key]
              kind = 1
            elsif Symbol === key
              return false unless utf8_storage_symbol?(key)
              kind = 1
            elsif String === key
              return false unless utf8_storage_string?(key)
              kind = 2
            elsif Integer === key
              kind = 3
            else
              return false
            end

            if key_kind.nil?
              key_kind = kind
            elsif key_kind != kind
              # Mixed key types (e.g. :user and "user", or 1 and "1") can collide in JSON.
              return false
            end

            return false unless fast_storage_value?(value, next_depth)
          end
          true
        end

        def fast_storage_array?(array, depth)
          return true if array.empty?

          next_depth = depth + 1
          return false if next_depth > STORAGE_MAX_NESTING
          # Fast C scan for homogeneous integer arrays such as StackProf raw samples.
          return true if Integer === array[0] && array.all?(Integer)

          array.each { |item| return false unless fast_storage_value?(item, next_depth) }
          true
        end

        def utf8_storage_string?(value)
          value.instance_of?(String) && (value.encoding == UTF_8 || value.ascii_only?) &&
            value.valid_encoding?
        end

        def utf8_storage_symbol?(value)
          name = value.name
          (name.encoding == UTF_8 || name.ascii_only?) && name.valid_encoding?
        end

        def generate_json(candidates = nil)
          return "null" if Thread.current[:mp_page_json_seen]&.key?(self)

          with_json_seen do
            data = @attributes.slice(*attributes_to_serialize).merge(extra_json)
            data[:n_plus_one] = candidates unless candidates.nil? || candidates.empty?
            begin
              ::JSON.generate(data, max_nesting: STORAGE_MAX_NESTING)
            rescue ::JSON::JSONError, EncodingError
              # App-supplied strings (custom fields, SQL, step names) may still hold invalid bytes.
              ::JSON.generate(sanitize_for_json(data), max_nesting: STORAGE_MAX_NESTING)
            end
          end
        end

        def with_json_seen
          seen = Thread.current[:mp_page_json_seen]
          created = seen.nil?
          if created
            seen = {}.compare_by_identity
            Thread.current[:mp_page_json_seen] = seen
          end
          seen[self] = true
          yield
        ensure
          if created
            Thread.current[:mp_page_json_seen] = nil
          else
            seen.delete(self)
          end
        end

        def sanitize_for_json(data)
          ancestors = {}.compare_by_identity
          ancestors[self] = true
          storage_value(data, ancestors)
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
              attrs =
                if Page === value
                  value.attributes.slice(*value.attributes_to_serialize).merge(value.extra_json)
                else
                  value.attributes
                end
              storage_value(attrs, ancestors)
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
