# frozen_string_literal: true

require "cgi/escape"
require "mini_profiler/agent/sql_shape"

module Rack
  class MiniProfiler
    module Agent
      # Both live timers and restored pages expose their fields through []. Never
      # follow parent pointers or change the page (MemoryStore shares the object).
      class Analysis
        Timer = Struct.new(:path, :label, :count, :elapsed, :total, :sql, :sql_count, :custom)
        Finding = Struct.new(:number, :events, :elapsed, :max)
        Event =
          Struct.new(:timer, :start, :elapsed, :cached, :text, :frames, :group, :finding, :site)
        Group =
          Struct.new(
            :id,
            :shape,
            :arities,
            :count,
            :cached,
            :elapsed,
            :max,
            :unavailable,
            :events,
            :findings,
          ) do
            def add(event, sizes)
              event.group = self
              events << event
              self.count += 1
              self.cached += 1 if event.cached
              self.elapsed += event.elapsed
              self.max = event.elapsed if event.elapsed > max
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

        attr_reader :timers, :events, :groups, :findings

        def initialize(root, summary: false, candidates: nil, shapes: {})
          @ref_events = {} if candidates&.any?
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
          @groups = group_events(shapes)
          @findings = @ref_events ? build_findings(candidates) : EMPTY_ARRAY
          @ref_events = nil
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

        LIBRARY_FRAME =
          %r{(?:\A|/)(?:gems|vendor|mini_profiler|site_ruby|vendor_ruby|ruby/\d+\.\d+)/}
        PLUGIN_FRAME = %r{(?:\A|/)((?:plugins|engines)/[^/:]+/[^:]+:\d+)}
        APP_FRAME = %r{(?:\A|/)((?:app|lib|config)/[^:]+:\d+)}
        TOPLEVEL_FRAME = %r{\A([^/:]+\.rb:\d+)}
        # Ruby 3.3 uses a backtick; newer Rubies may include the class/module.
        METHOD_LABEL =
          /:in [`']((?:block(?: \(\d+ levels\))? in )?(?:\w+(?:::\w+)*[.#])?[a-zA-Z_]\w*[!?=]?)'\z/

        def self.decode_sql(text)
          utf8 = Agent.utf8(text)
          return utf8 unless utf8.include?("&")

          if CGI_UNESCAPE_STRICT && !utf8.match?(NON_ERB_ENTITY)
            CGI.unescapeHTML(utf8)
          else
            utf8.gsub(SQL_ESCAPE, SQL_ENTITIES)
          end
        end

        # Keep detector and missing-statement identity independent of method names.
        def self.site(line)
          return if line.match?(LIBRARY_FRAME)
          line[PLUGIN_FRAME, 1] || line[APP_FRAME, 1] || line[TOPLEVEL_FRAME, 1]
        end

        def self.first_frame(trace)
          Agent
            .utf8(trace)
            .each_line do |line|
              frame = site(line)
              return frame if frame
            end
          nil
        end

        def self.frames(trace, limit: nil, labels: false)
          frames = []
          Agent
            .utf8(trace)
            .each_line(chomp: true) do |line|
              next unless (frame = site(line))
              frame = labeled_frame(frame, line) if labels
              frames << frame unless frames.last == frame
              break if limit && frames.size >= limit
            end
          frames
        end

        def self.labeled_frame(site, line)
          label = line[METHOD_LABEL, 1]
          return site unless label && label.bytesize <= 80
          return site if label.match?(/_app_views_|_erb__|0x[0-9a-fA-F]{4,}/)
          "#{site} #{label}"
        end
        private_class_method :site, :labeled_frame

        private

        def visit(node, path)
          timer = @by_path[path] ||= Timer.new(path, nil, 0, 0.0, 0.0, 0.0, 0, {})
          children = node[:children] || []
          duration = node[:duration_milliseconds].to_f
          timer.count += 1
          timer.total += duration
          timer.elapsed +=
            node[:duration_without_children_milliseconds] ||
              duration - children.sum { |child| child[:duration_milliseconds].to_f }
          timer.sql += node[:sql_timings_duration_milliseconds].to_f
          add_custom_stats(timer, node)

          sql_timings = node[:sql_timings]
          timer.sql_count += sql_timings.size if sql_timings
          # The browser references each timer's *original* SQL indices, not the
          # order in which events appear in the chronological report.
          if @ref_events && (id = node[:id]) && sql_timings
            # A duplicate ID makes references to this timer ambiguous.
            @ref_events[id] = @ref_events.key?(id) ? nil : []
            refs = @ref_events[id]
          end
          sql_timings&.each do |sql|
            attrs = Hash === sql || !sql.respond_to?(:attributes) ? sql : sql.attributes
            raw_text = attrs[:formatted_command_string]
            text = raw_text ? (@decoded_cache[raw_text] ||= Analysis.decode_sql(raw_text)) : nil
            trace = attrs[:stack_trace_snippet]
            frames =
              trace ? (@frames_cache[trace] ||= Analysis.frames(trace, labels: true)) : EMPTY_ARRAY
            site = Analysis.first_frame(trace) unless raw_text || !trace
            event =
              Event.new(
                timer,
                attrs[:start_milliseconds],
                attrs[:duration_milliseconds].to_f,
                attrs[:cached],
                text,
                frames,
                nil,
                nil,
                site,
              )
            @events << event
            refs << event if refs
          end
          children.each do |child|
            name = Agent.utf8(child[:name])
            # Our Net::HTTP patch records request.path, including its query.
            name = name.partition("?").first.partition("#").first if name.start_with?("Net::HTTP ")
            visit(child, path + [name])
          end
        end

        def add_custom_stats(timer, node)
          node[:custom_timing_stats]&.each do |type, stats|
            entry = timer.custom[Agent.utf8(type)] ||= { count: 0, duration: 0.0 }
            entry[:count] += stats[:count] || node[:custom_timings]&.dig(type)&.size || 0
            entry[:duration] += stats[:duration].to_f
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

        def group_events(shapes)
          all_groups = []
          sql_groups = {}
          unparsed_groups = {}
          unavailable_groups = {}
          events.each do |event|
            shape =
              shapes.fetch(event.text) { |text| shapes[text] = SqlShape.parse(text) } if event.text
            if shape
              bucket = sql_groups
              key = shape.key
            elsif event.text
              bucket = unparsed_groups
              key = event.text
            else
              bucket = unavailable_groups
              key = event.site || event.timer.path
            end
            group = bucket[key]
            unless group
              group =
                Group.new(
                  all_groups.size + 1,
                  shape,
                  [],
                  0,
                  0,
                  0.0,
                  0.0,
                  event.text.nil?,
                  [],
                  @ref_events ? [] : EMPTY_ARRAY,
                )
              bucket[key] = group
              all_groups << group
            end
            group.add(event, shape ? shape.arities : EMPTY_ARRAY)
          end
          all_groups.sort_by! { |g| [-g.elapsed, g.id] }
        end

        def build_findings(candidates)
          candidates.filter_map.with_index do |candidate, index|
            refs = candidate[:queries]
            matches = refs.map { |id, i| @ref_events[id]&.at(i) if i.is_a?(Integer) && i >= 0 }
            group = matches.first&.group
            next unless group && refs.uniq.size == refs.size
            unless matches.all? { |event| event && !event.finding && event.group.equal?(group) }
              next
            end
            finding =
              Finding.new(index + 1, matches, matches.sum(&:elapsed), matches.map(&:elapsed).max)
            matches.each { |event| event.finding = finding }
            group.findings << finding
            finding
          end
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
