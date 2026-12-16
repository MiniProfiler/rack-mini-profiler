# frozen_string_literal: true

require "cgi/escape"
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
              i = 0
              while i < sizes.size
                size = sizes[i]
                if (pair = arities[i])
                  pair[0] = size if size < pair[0]
                  pair[1] = size if size > pair[1]
                else
                  arities[i] = [size, size]
                end
                i += 1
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
          @decoded_cache = {}
          visit(root, [])
          @frames_cache = nil
          @decoded_cache = nil
          @timers = @by_path.values.sort_by.with_index { |t, i| [-t.elapsed, i] }
          label_timers(summary)
          unless sorted_events?(@events)
            @events = @events.sort_by.with_index { |e, i| [e.start || Float::INFINITY, i] }
          end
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
        # Entities CGI.unescapeHTML decodes that ERB::Util.html_escape never emits.
        NON_ERB_ENTITY = /&(?:apos;|#(?!39;|x27;))/
        CGI_UNESCAPE_STRICT =
          CGI.unescapeHTML("&AMP;") == "&AMP;" && CGI.unescapeHTML("&aMp;") == "&aMp;" &&
            CGI.unescapeHTML("&nbsp;") == "&nbsp;"

        LIBRARY_FRAME = %r{(?:\A|/)(?:gems|vendor|mini_profiler|ruby/\d+\.\d+)/}
        APP_FRAME = %r{(?:\A|/)((?:app|lib|config)/[^:]+:\d+)}
        TOPLEVEL_FRAME = %r{\A([^/:]+\.rb:\d+)}

        def self.decode_sql(text)
          utf8 = Agent.utf8(text)
          return utf8 unless utf8.include?("&")

          if CGI_UNESCAPE_STRICT && !utf8.match?(NON_ERB_ENTITY)
            CGI.unescapeHTML(utf8)
          else
            utf8.gsub(SQL_ESCAPE, SQL_ENTITIES)
          end
        end

        def self.first_frame(trace)
          Agent
            .utf8(trace)
            .each_line do |line|
              next if line.match?(LIBRARY_FRAME)
              frame = line[APP_FRAME, 1] || line[TOPLEVEL_FRAME, 1]
              return frame if frame
            end
          nil
        end

        def self.frames(trace, limit: 3)
          frames = []
          Agent
            .utf8(trace)
            .each_line do |line|
              next if line.match?(LIBRARY_FRAME)
              # Rails strips its root. Also accept application-relative filenames
              # from Rack apps with custom backtrace filters (e.g. sample.rb:42).
              frame = line[APP_FRAME, 1] || line[TOPLEVEL_FRAME, 1]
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
            attrs =
              if Hash === sql
                sql
              elsif sql.respond_to?(:attributes)
                sql.attributes
              else
                sql
              end
            raw_text = attrs[:formatted_command_string]
            text = raw_text ? (@decoded_cache[raw_text] ||= Analysis.decode_sql(raw_text)) : nil
            trace = attrs[:stack_trace_snippet]
            frames = trace ? (@frames_cache[trace] ||= Analysis.frames(trace)) : EMPTY_ARRAY
            @events << Event.new(
              timer,
              attrs[:start_milliseconds],
              attrs[:duration_milliseconds].to_f,
              attrs[:cached],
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

        def sorted_events?(events)
          prev = -Float::INFINITY
          events.each do |event|
            cur = event.start || Float::INFINITY
            return false unless cur >= prev
            prev = cur
          end
          true
        end

        def group_events
          all_groups = []
          sql_groups = {}
          unparsed_groups = {}
          unavailable_groups = {}
          shapes = Hash.new { |cache, text| cache[text] = SqlShape.parse(text) }
          events.each do |event|
            shape = shapes[event.text] if event.text
            if shape
              bucket = sql_groups
              key = shape.key
            elsif event.text
              bucket = unparsed_groups
              key = event.text
            else
              bucket = unavailable_groups
              key = event.frames.first || event.timer.path
            end
            group = bucket[key]
            unless group
              group =
                Group.new(
                  all_groups.size + 1,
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
              bucket[key] = group
              all_groups << group
            end
            group.add(event, shape ? shape.arities : EMPTY_ARRAY)
          end
          all_groups.sort_by! { |g| [-g.elapsed, g.id] }
        end
      end

      def self.utf8(value)
        text = value.to_s
        enc = text.encoding
        if enc == Encoding::UTF_8
          return text.valid_encoding? ? text : text.scrub
        elsif enc == Encoding::BINARY
          text = text.dup.force_encoding(Encoding::UTF_8)
          return text.valid_encoding? ? text : text.scrub
        end
        text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
    end
  end
end
