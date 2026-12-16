# frozen_string_literal: true

require "mini_profiler/agent/sql_shape"

module Rack
  class MiniProfiler
    module Agent
      # Both live timers and restored pages expose their fields through []. Never
      # follow parent pointers or change the page (MemoryStore shares the object).
      class Analysis
        Timer = Struct.new(:path, :label, :count, :elapsed, :total, :sql)
        Event = Struct.new(:timer, :start, :elapsed, :cached, :text, :frames, :group)
        Group =
          Struct.new(
            :id,
            :shape,
            :arities,
            :timer,
            :count,
            :cached,
            :elapsed,
            :max,
            :sites,
            :unavailable,
          ) do
            def add(event, sizes)
              event.group = self
              self.count += 1
              self.cached += 1 if event.cached
              self.elapsed += event.elapsed
              self.max = event.elapsed if event.elapsed > max
              sites[event.frames.first] += 1 unless event.frames.empty?
              sizes.each_with_index do |size, i|
                min, max = arities[i] || [size, size]
                arities[i] = [[min, size].min, [max, size].max]
              end
            end

            def label(compact:)
              return "unavailable" if unavailable
              shape ? shape.label(arities, compact: compact) : "unparsed"
            end
          end

        EMPTY_ARRAY = [].freeze

        attr_reader :timers, :events, :groups

        def initialize(root, summary: false)
          @events = []
          @by_path = {}
          @frames_cache = {}
          visit(root, [])
          @frames_cache = nil
          @timers = @by_path.values.sort_by.with_index { |t, i| [-t.elapsed, i] }
          label_timers(summary)
          @events = @events.sort_by.with_index { |e, i| [e.start || Float::INFINITY, i] }
          @groups = group_events
        end

        def most_repeated
          groups
            .reject(&:unavailable)
            .select { |g| g.count - g.cached >= 2 }
            .max_by { |g| [g.count - g.cached, -g.id] }
        end

        # Decode only ERB::Util.html_escape's entities, once. Numeric entities in
        # legacy recordings may be part of the SQL itself, not profiler escaping.
        SQL_ENTITIES = {
          "&amp;" => "&",
          "&lt;" => "<",
          "&gt;" => ">",
          "&quot;" => '"',
          "&#39;" => "'",
          "&#x27;" => "'",
        }.freeze
        SQL_ESCAPE = Regexp.union(SQL_ENTITIES.keys)

        def self.decode_sql(text)
          utf8 = Agent.utf8(text)
          utf8.include?("&") ? utf8.gsub(SQL_ESCAPE, SQL_ENTITIES) : utf8
        end

        def self.frames(trace, limit: 3)
          frames = []
          Agent
            .utf8(trace)
            .each_line do |line|
              next if line.match?(%r{(?:\A|/)(?:gems|vendor|mini_profiler|ruby/\d+\.\d+)/})
              # Rails strips its root. Also accept application-relative filenames
              # from Rack apps with custom backtrace filters (e.g. sample.rb:42).
              frame =
                line[%r{(?:\A|/)((?:app|lib|config)/[^:]+:\d+)}, 1] ||
                  line[%r{\A([^/:]+\.rb:\d+)}, 1]
              frames << frame if frame && !frames.include?(frame)
              break if frames.size == limit
            end
          frames
        end

        private

        def visit(node, path)
          timer = @by_path[path] ||= Timer.new(path, nil, 0, 0.0, 0.0, 0.0)
          children = node[:children] || []
          duration = node[:duration_milliseconds].to_f
          timer.count += 1
          timer.total += duration
          timer.elapsed +=
            node[:duration_without_children_milliseconds] ||
              duration - children.sum { |child| child[:duration_milliseconds].to_f }
          timer.sql += node[:sql_timings_duration_milliseconds].to_f

          node[:sql_timings]&.each do |sql|
            text = sql[:formatted_command_string]
            text = Analysis.decode_sql(text) if text
            trace = sql[:stack_trace_snippet]
            frames = trace ? (@frames_cache[trace] ||= Analysis.frames(trace)) : EMPTY_ARRAY
            @events << Event.new(
              timer,
              sql[:start_milliseconds],
              sql[:duration_milliseconds].to_f,
              sql[:cached],
              text,
              frames,
            )
          end
          children.each do |child|
            name = Agent.utf8(child[:name])
            # Our Net::HTTP patch records request.path, including its query.
            name = name.partition("?").first.partition("#").first if name.start_with?("Net::HTTP ")
            visit(child, path + [name])
          end
        end

        def label_timers(summary)
          timers.each do |timer|
            names = summary ? timer.path.last(2) : timer.path
            timer.label =
              (
                if names.empty?
                  "request"
                else
                  names
                    .map { |name| name.sub(/\A(?:Rendering|Executing(?: action)?): /, "") }
                    .join(" > ")
                end
              )
          end
          timers
            .group_by(&:label)
            .each_value do |duplicates|
              next if duplicates.size == 1
              duplicates.each { |t| t.label = (["request"] + t.path).join(" > ") }
            end
        end

        def group_events
          groups = {}
          shapes = Hash.new { |cache, text| cache[text] = SqlShape.parse(text) }
          events.each do |event|
            shape = shapes[event.text] if event.text
            key =
              if shape
                [:sql, shape.key]
              elsif event.text
                [:unparsed, event.text]
              else
                [:unavailable, event.frames.first || event.timer.path]
              end
            group =
              groups[key] ||= Group.new(
                groups.size + 1,
                shape,
                [],
                event.timer,
                0,
                0,
                0.0,
                0.0,
                Hash.new(0),
                event.text.nil?,
              )
            group.add(event, shape ? shape.arities : EMPTY_ARRAY)
          end
          groups.values.sort_by { |g| [-g.elapsed, g.id] }
        end
      end

      def self.utf8(value)
        text = value.to_s
        text = text.dup.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
        return text.valid_encoding? ? text : text.scrub if text.encoding == Encoding::UTF_8
        text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
    end
  end
end
