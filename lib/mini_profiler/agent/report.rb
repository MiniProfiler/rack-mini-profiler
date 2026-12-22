# frozen_string_literal: true

require "mini_profiler/agent/analysis"
require "mini_profiler/n_plus_one_detector"

module Rack
  class MiniProfiler
    module Agent
      class Report
        LIMITS = { "summary" => 3072, "default" => 24_576 }.freeze
        HEADLINE_LIMIT = 512
        TIMERS = "## Timers (self/total ms)"
        POSSIBLE_N_PLUS_ONE = "## Possible N+1s"
        SINGLETON_GROUPS = { "summary" => 12, "default" => 24 }.freeze
        EXPENSIVE_GROUPS = 3
        MIN_CHAIN_BYTES = 48
        MIN_SQL_BYTES = 16

        def initialize(page, detail:, more: nil)
          @page = page
          @detail = detail
          @summary = detail == "summary"
          @more = more
          @custom =
            (page[:custom_timing_stats] || {}).sort_by do |type, stats|
              [-stats[:duration].to_f, type.to_s]
            end
          @headline = headline
          shapes = {}
          candidates = NPlusOneDetector.detect(page, parsed_shapes: shapes)
          @data =
            Analysis.new(page[:root], summary: @summary, candidates: candidates, shapes: shapes)
          @notes = +""
          missing = @data.events.count { |e| e.frames.empty? }
          if missing > 0
            @notes << "No application frames for #{missing} of #{@data.events.size} SQL events; showing owning timers.\n"
          end
          if candidates.nil? && @data.events.count { |e| !e.cached } >= NPlusOneDetector::THRESHOLD
            @notes << "N+1 analysis unavailable.\n"
          end
        end

        # Count the exact same chunks we will serve, before committing the HTTP
        # status. A truncated detailed download must never look like a success.
        def body(max_bytes:)
          return [compact_report] unless @detail == "high"

          chunks = []
          size = 0
          detailed do |chunk|
            size += chunk.bytesize
            return nil if size > max_bytes
            chunks << chunk
          end
          chunks.each
        end

        private

        def ms(value)
          return "?" if value.nil?
          return "<0.1" if value.positive? && value < 0.1
          return ">-0.1" if value.negative? && value > -0.1
          return format("%.3g", value) if value.abs >= 1e12
          format("%.1f", value).delete_suffix(".0")
        end

        def markdown_text(value, path: false)
          text = Agent.utf8(value)
          text = text.split(/[?#]/, 2).first.to_s if path
          text = text.gsub(/[[:cntrl:]\u2028\u2029]/, " ").strip

          # Entities keep delimiters literal in the renderer, even if a byte
          # budget clips a field. Leave ordinary filenames and SQL punctuation alone.
          # Markdown HTML and URL autolinks need a letter, "/", "!" or "?" after
          # "<"; email autolinks such as <1@localhost> need an "@" before the
          # next ">". Operators such as <=, <> and <@ stay readable.
          text =
            text.gsub(
              %r{[\\&\[\]`|~]|<(?=[A-Za-z/!?]|[^\s<>@]++@[A-Za-z0-9][^\s<>@]*+>)|(?<= )#},
            ) { |c| "&##{c.ord};" }
          text = text.sub(/\A[+*=>#-]|\A[0-9]{1,9}\K[.)]/) { |c| "&##{c.ord};" }
          # GFM can autolink email after decoding entities, so break the address
          # with a zero-width space. URL triggers are checked before decoding.
          text
            .gsub(%r{:(?=//)}, "&#58;")
            .gsub(/(?<=(?i:www))\./, "&#46;")
            .gsub(/(?<=[\w.+-])@(?=[\w-]++\.)/, "&#64;&#8203;")
        end

        def clip(string, bytes, tail: false)
          return string if string.bytesize <= bytes
          return "" if bytes < 3
          length = bytes - 3
          return "…" if length.zero?
          if tail
            "…" + string.byteslice(-length, length).scrub("")
          else
            string.byteslice(0, length).scrub("") + "…"
          end
        end

        def trips(count)
          count ? " (#{quantity(count, "round trip")})" : ""
        end

        def hit_counts(stats)
          return "" unless stats[:hits]
          misses = stats[:misses].to_i
          " (#{quantity(stats[:hits], "hit")}, #{misses} #{misses == 1 ? "miss" : "misses"})"
        end

        def custom_row(type, stats)
          "#{markdown_text(type)} #{stats[:count]}x #{ms(stats[:duration])}ms" \
            "#{trips(stats[:round_trips])}#{hit_counts(stats)}"
        end

        def headline
          method = clip(markdown_text(@page[:request_method] || "?"), 16)
          path = markdown_text(@page[:request_path], path: true)
          path = "?" if path.empty?
          sql = @page[:sql_count].to_i
          totals =
            "#{@page[:response_status] || "?"} #{ms(@page[:root][:duration_milliseconds])}ms | SQL #{sql}x"
          totals << " #{ms(@page[:duration_milliseconds_in_sql])}ms" if sql > 0
          cached = @page[:cached_sql_count].to_i
          counts = []
          counts << "#{cached} cached" if cached > 0
          if sql > 0 && @page[:db_round_trips]
            counts << quantity(@page[:db_round_trips], "round trip")
          end
          totals << " (#{counts.join(", ")})" unless counts.empty?
          # Keep Redis exchanges visible even when a long path crowds out custom timings.
          exchanges, remaining = @custom.partition { |_, stats| stats[:round_trips] }
          exchanges.each { |type, stats| totals << " | #{custom_row(type, stats)}" }
          line =
            "#{method} #{clip(path, HEADLINE_LIMIT - method.bytesize - totals.bytesize - 32)} #{totals}"
          remaining.each_with_index do |(type, stats), i|
            part = " | #{custom_row(type, stats)}"
            if line.bytesize + part.bytesize + 24 > HEADLINE_LIMIT
              line << " | +#{remaining.size - i} types"
              break
            end
            line << part
          end
          clip(line, HEADLINE_LIMIT - 1) + "\n"
        end

        def timer_row(timer, limit = nil)
          label = markdown_text(timer.label)
          suffix = timer.count > 1 ? " #{timer.count}x" : +""
          suffix << " #{ms(timer.elapsed)}/#{ms(timer.total)}"
          details = []
          if timer.sql_count > 0 || timer.sql > 0
            details << "SQL #{timer.sql_count}x #{ms(timer.sql)}ms"
          end
          timer
            .custom
            .sort_by { |type, stats| [-stats[:duration], type] }
            .each do |type, stats|
              part = custom_row(type, stats)
              if limit && details.sum(&:bytesize) + 2 * details.size + part.bytesize > limit / 2
                details << "…"
                break
              end
              details << part
            end
          suffix << " (#{details.join(", ")})" unless details.empty?
          suffix << " [overlap]" if timer.elapsed < 0 || timer.sql > timer.elapsed
          if limit
            room = limit - suffix.bytesize - 3
            return if room < 12
            label = clip(label, room, tail: true)
          end
          "- #{label}#{suffix}\n"
        end

        # Count before escaping or shortening. Different callers can share the same
        # helper at the top of the stack, and even the same first few frames.
        def ranked(events)
          counts = Hash.new(0)
          events.each { |event| counts[yield(event)] += 1 }
          counts.sort_by.with_index { |(_, count), i| [-count, i] }
        end

        def timer_names(events, limit)
          timers = ranked(events) { |event| event.timer.label }
          output = +""
          reserve = timers.size > 1 ? " (+#{quantity(timers.size, "timer")})".bytesize : 0
          timers.each_with_index do |(name, count), i|
            prefix = timers.size > 1 ? "#{count}x " : ""
            room = limit - output.bytesize - prefix.bytesize - reserve
            room -= 2 unless i.zero?
            label = markdown_text(name)
            if i > 0 && label.bytesize > room
              output << " (+#{quantity(timers.size - i, "timer")})"
              break
            end
            output << ", " unless i.zero?
            output << prefix << clip(label, room, tail: true)
          end
          output
        end

        def chain_lines(events, depth, limit, finding: false)
          return "" if limit < MIN_CHAIN_BYTES
          chains =
            ranked(events) { |event| event.frames.empty? ? [event.timer.label] : event.frames }
          output = +""
          shown = 0
          chains.each do |frames, count|
            break if shown > 0 && (@summary || output.bytesize + 80 > limit)
            line = finding ? +"    " : +"  "
            line << "#{count}x " if !@summary && chains.size > 1
            # These markers can only shrink as we show more of the chain.
            reserve = 1 # newline
            reserve += " (+#{quantity(frames.size, "frame")})".bytesize if frames.size > 1
            reserve += " (+#{quantity(chains.size, "chain")})".bytesize if chains.size > 1
            previous = nil
            separator = finding && !@summary ? "\n      " : " > "
            frames.each_with_index do |frame, i|
              # Shorten consecutive locations in one file, not the site identity.
              path, _, location = frame.partition(":")
              text = markdown_text(path == previous ? ":#{location}" : frame)
              previous = path
              room = limit - output.bytesize - line.bytesize - reserve
              if i == depth || (i > 0 && text.bytesize + separator.bytesize > room)
                line << " (+#{quantity(frames.size - i, "frame")})"
                break
              end
              line << separator unless i.zero?
              line << clip(text, room, tail: true)
            end
            output << line << "\n"
            shown += 1
          end
          left = chains.size - shown
          output = "#{output.chomp} (+#{quantity(left, "chain")})\n" if left > 0
          output
        end

        def sql_prefix(group)
          prefix = "- q#{group.id} #{group.count}x #{ms(group.elapsed)}ms"
          prefix << " max #{ms(group.max)}ms" if group.count > 1
          prefix << " (#{group.cached} cached)" if group.cached > 0
          prefix
        end

        def sql_label(group, compact:)
          compact ||= @summary
          label = markdown_text(group.label(compact: compact))
          label = markdown_text(group.label(compact: true)) if !compact && label.bytesize > 160
          cap = @summary ? 200 : 400
          clip(label, cap)
        end

        def group_caller_depth(group)
          if @expensive_groups.key?(group)
            @summary ? 2 : 6
          elsif @summary
            1
          else
            group.count > 1 ? 4 : 2
          end
        end

        def sql_row(group, limit)
          prefix = sql_prefix(group)
          room = limit - prefix.bytesize - 2 # space and newline
          # A long statement must leave room for its source, especially when
          # packing the final rows into less than the usual per-row budget.
          label_limit = group.findings.empty? ? room - MIN_CHAIN_BYTES : room / 2
          return if label_limit < MIN_SQL_BYTES
          label = clip(sql_label(group, compact: false), label_limit)
          if group.findings.empty?
            lines = chain_lines(group.events, group_caller_depth(group), room - label.bytesize)
          else
            lines = finding_lines(group, room - label.bytesize)
            # A subset with omission counts may need more than half the row.
            unless lines
              lines = finding_lines(group, room - MIN_SQL_BYTES)
              return unless lines
              label = clip(label, room - lines.bytesize)
            end
          end
          "#{prefix} #{label}\n#{lines}"
        end

        def omitted_findings(count, calls)
          count.zero? ? "" : "  +#{quantity(count, "finding")}: #{quantity(calls, "call")}\n"
        end

        # Each selected warning gets its timer and (when recorded) a caller
        # before we spend the remaining bytes on deeper stacks.
        def finding_lines(group, limit)
          other = group.events.reject(&:finding)
          remainder = other.empty? ? "" : "  Other: #{other.size}x #{ms(other.sum(&:elapsed))}ms\n"
          left = limit - remainder.bytesize
          calls = group.count - other.size
          selected = []
          stacks = 0
          group.findings.each_with_index do |finding, i|
            events = finding.events
            line = +"  ##{finding.number}"
            if events.size < group.count
              line << " #{events.size}x #{ms(finding.elapsed)}ms max #{ms(finding.max)}ms"
            end
            line << " in "
            with_stack = !events.first.frames.empty?
            reserve = (stacks + (with_stack ? 1 : 0)) * MIN_CHAIN_BYTES
            reserve += omitted_findings(group.findings.size - i - 1, calls - events.size).bytesize
            room = left - reserve - line.bytesize - 1
            break if room < 32
            line << timer_names(events, [room, @summary ? 144 : 320].min) << "\n"
            selected << [line, with_stack ? events : nil]
            stacks += 1 if with_stack
            calls -= events.size
            left -= line.bytesize
          end
          return if selected.empty?
          omitted = omitted_findings(group.findings.size - selected.size, calls)
          left -= omitted.bytesize
          output = +""
          selected.each do |line, events|
            output << line
            next unless events
            chains = chain_lines(events, @summary ? 4 : 10, left / stacks, finding: true)
            output << chains
            left -= chains.bytesize
            stacks -= 1
          end
          output << omitted << remainder
        end

        def compact_report
          timers = @data.timers
          groups = @data.groups
          flagged, ordinary = groups.partition { |group| group.findings.any? }
          flagged.sort_by! { |group| group.findings.first.number }
          @expensive_groups = {}.compare_by_identity
          ordinary.first(EXPENSIVE_GROUPS).each { |group| @expensive_groups[group] = true }
          singletons = 0
          useful =
            ordinary.select do |group|
              group.count > 1 || (singletons += 1) <= SINGLETON_GROUPS.fetch(@detail)
            end
          priority = [flagged.first, timers.first, groups.first, @data.most_repeated].compact
          rest = (timers + useful).sort_by.with_index { |item, i| [-item.elapsed, i] }
          rows = {}.compare_by_identity
          text = @headline + @notes
          sections = { POSSIBLE_N_PLUS_ONE => flagged, TIMERS => timers, "## SQL" => ordinary }
          sections.delete_if { |_, items| items.empty? }
          # Counts can only shrink. Reserve the widest duration ms can print,
          # since omitting a subset can change both the sign and precision.
          remaining = LIMITS.fetch(@detail) - text.bytesize
          sections.each do |title, items|
            remaining -=
              title.bytesize + 2 + omission_lines(title, items, "-999999999999.9").bytesize
          end
          soft = @summary ? 512 : 2048
          link = @more ? "\nMore: #{@more}\n" : ""
          # The first warning and hottest rows take precedence over a long URL.
          priority << link unless link.empty?
          (priority + flagged + rest).each do |item|
            next if rows.key?(item)
            limit = [remaining, soft].min
            entry =
              case item
              when String
                item
              when Analysis::Timer
                timer_row(item, limit)
              else
                sql_row(item, limit)
              end
            next if !entry || entry.bytesize > remaining
            rows[item] = entry
            remaining -= entry.bytesize
            break if remaining < 32
          end
          sections.each do |title, items|
            text << "\n#{title}\n"
            omitted = items.reject { |item| rows.key?(item) }
            items.each { |item| text << rows[item] if rows.key?(item) }
            text << omission_lines(title, omitted, ms(omitted.sum(&:elapsed))) unless omitted.empty?
          end
          text << rows.fetch(link, "")
        end

        def omission_lines(title, omitted, duration)
          text = +""
          if title == POSSIBLE_N_PLUS_ONE
            findings = omitted.flat_map(&:findings)
            text << "- #{quantity(findings.size, "more finding")}: #{quantity(findings.sum { |f| f.events.size }, "matching call")}\n"
          end
          if title == TIMERS
            text << "- #{quantity(omitted.size, "more timer")}: #{duration}ms self\n"
          else
            text << "- #{quantity(omitted.size, "more group")}: #{quantity(omitted.sum(&:count), "call")}, #{duration}ms\n"
          end
          text
        end

        def quantity(count, noun)
          "#{count} #{noun}#{"s" unless count == 1}"
        end

        def detailed
          events = @data.events
          missing = events.count { |e| e.text.nil? }
          yield @headline
          yield(
            "SQL coverage: #{quantity(events.size, "event")}, #{quantity(events.size - missing, "statement")}, #{missing} unavailable\n"
          )
          yield @notes unless @notes.empty?
          yield "\n#{TIMERS}\n"
          @data.timers.each { |timer| yield timer_row(timer) }
          unless @custom.empty?
            yield "\n## Custom timings\n"
            @custom.each { |type, stats| yield "- #{custom_row(type, stats)}\n" }
          end
          return if events.empty?
          yield "\n## SQL groups\n"
          @data.groups.each do |group|
            yield "#{sql_prefix(group)} #{sql_label(group, compact: true)}\n"
          end
          yield "\n## SQL events\n"
          stack_lines = {}.compare_by_identity
          events.each_with_index do |event, i|
            # Start offsets can be slightly negative: the capture clock is
            # quantized to whole milliseconds before subtracting SQL duration.
            offset =
              event.start ? format("%+.1fms", event.start.round(1) + 0.0).sub(".0ms", "ms") : "?"
            warning = event.finding ? " | Possible N+1 ##{event.finding.number}" : ""
            yield(
              "### SQL #{i + 1} q#{event.group.id} | #{offset} #{ms(event.elapsed)}ms#{" cached" if event.cached} | #{markdown_text(event.timer.label)}#{warning}\n"
            )
            frames = event.frames
            lines =
              stack_lines[frames] ||= frames
                .first(12)
                .map { |frame| "At: #{markdown_text(frame)}\n" }
            lines.each { |line| yield line }
            if frames.size > 12
              left = frames.size - 12
              yield "At: … (+#{left} more #{left == 1 ? "frame" : "frames"})\n"
            end
            yield "\n"
            sql = event.text || "SQL unavailable (redacted or not captured)"
            sql.each_line("\n", chomp: true) do |line|
              safe =
                line.gsub(/[\x00-\x08\x0b-\x1f\u007f-\u009f\u2028\u2029]/) do |c|
                  format(c.ord < 0x100 ? '\\x%02x' : '\\u%04x', c.ord)
                end
              yield "    #{safe}\n"
            end
            yield "\n"
          end
        end
      end
    end
  end
end
