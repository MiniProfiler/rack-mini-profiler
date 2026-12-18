# frozen_string_literal: true

require "mini_profiler/agent/analysis"

module Rack
  class MiniProfiler
    module Agent
      class Report
        LIMITS = { "summary" => 3072, "default" => 24_576 }.freeze
        HEADLINE_LIMIT = 512
        TIMERS = "## Timers (self/total ms)"

        def initialize(page, detail:, more: nil)
          @page = page
          @detail = detail
          @summary = detail == "summary"
          @more = more
          @custom =
            page[:custom_timing_stats].sort_by { |type, stats| [-stats[:duration], type.to_s] }
          @headline = headline
          @data = Analysis.new(page[:root], summary: @summary)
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

        def custom_row(type, stats)
          "#{markdown_text(type)} #{stats[:count]}x #{ms(stats[:duration])}ms#{trips(stats[:round_trips])}"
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
          suffix << " (#{ms(timer.sql)} SQL)" if timer.sql > 0
          suffix << " [overlap]" if timer.elapsed < 0 || timer.sql > timer.elapsed
          label = clip(label, limit - suffix.bytesize - 3, tail: true) if limit
          "- #{label}#{suffix}\n"
        end

        def locations(group, limit)
          sites = group.sites.sort_by.with_index { |(_, count), i| [-count, i] }
          if sites.empty?
            return "  #{clip(markdown_text(group.timer.label), limit - 3, tail: true)}\n"
          end
          output = +""
          sites.each_with_index do |(site, count), i|
            break if i > 0 && @summary
            prefix = !@summary && sites.size > 1 ? "#{count}x " : ""
            room = limit - output.bytesize - prefix.bytesize - 32
            text = markdown_text(site)
            break if i > 0 && text.bytesize > room
            output << "  #{prefix}#{clip(text, room, tail: true)}\n"
          end
          left = sites.size - output.count("\n")
          output = "#{output.chomp} (+#{left} #{left == 1 ? "site" : "sites"})\n" if left > 0
          output
        end

        def sql_row(group, limit, index: false)
          prefix = "- q#{group.id} #{group.count}x #{ms(group.elapsed)}ms"
          prefix << " max #{ms(group.max)}ms" if group.count > 1
          prefix << " (#{group.cached} cached)" if group.cached > 0
          sites = index ? "" : locations(group, limit / 2)
          room = limit - prefix.bytesize - sites.bytesize - 2
          label = markdown_text(group.label(compact: @summary || index))
          if label.bytesize > room && !@summary && !index
            label = markdown_text(group.label(compact: true))
          end
          "#{prefix} #{clip(label, room)}\n#{sites}"
        end

        def row(item, limit)
          item.is_a?(Analysis::Timer) ? timer_row(item, limit) : sql_row(item, limit)
        end

        def compact_report
          limit = LIMITS.fetch(@detail)
          soft = @summary ? 512 : 2048
          timers = @data.timers
          groups = @data.groups
          # Cover both dominant costs and a possible N+1, even if local queries
          # are individually cheap. Then share the remaining space by impact.
          priority = [groups.first, timers.first, @data.most_repeated].compact.uniq
          rest = (timers + groups).sort_by.with_index { |item, i| [-item.elapsed, i] }
          rows = {}.compare_by_identity
          # Room for both section headings and both omission counters.
          remaining = limit - @headline.bytesize - 192
          priority.each do |item|
            rows[item] = row(item, soft)
            remaining -= rows[item].bytesize
          end
          link = @more ? "\nMore: #{@more}\n" : ""
          link = "" if link.bytesize > remaining
          remaining -= link.bytesize
          rest.each do |item|
            next if rows.key?(item)
            break if remaining < 32
            entry = row(item, soft)
            next if entry.bytesize > remaining
            rows[item] = entry
            remaining -= entry.bytesize
          end
          # Spend spare space on detail only after the other rows had a chance.
          rows.each do |item, entry|
            break if remaining <= 0
            expanded = row(item, soft + remaining)
            delta = expanded.bytesize - entry.bytesize
            next unless delta.positive? && delta <= remaining
            rows[item] = expanded
            remaining -= delta
          end
          text = @headline.dup
          append_section(text, TIMERS, timers, rows)
          append_section(text, "## SQL", groups, rows)
          text << link
        end

        def append_section(text, title, items, rows)
          return if items.empty?
          text << "\n#{title}\n"
          omitted = items.reject { |item| rows.key?(item) }
          items.each { |item| text << rows[item] if rows.key?(item) }
          return if omitted.empty?
          duration = ms(omitted.sum(&:elapsed))
          if title == TIMERS
            text << "- #{quantity(omitted.size, "more timer")}: #{duration}ms self\n"
          else
            text << "- #{quantity(omitted.size, "more group")}: #{quantity(omitted.sum(&:count), "call")}, #{duration}ms\n"
          end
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
          yield "\n#{TIMERS}\n"
          @data.timers.each { |timer| yield timer_row(timer) }
          unless @custom.empty?
            yield "\n## Custom timings\n"
            @custom.each { |type, stats| yield "- #{custom_row(type, stats)}\n" }
          end
          return if events.empty?
          yield "\n## SQL groups\n"
          @data.groups.each { |group| yield sql_row(group, 512, index: true) }
          yield "\n## SQL events\n"
          events.each_with_index do |event, i|
            # Start offsets can be slightly negative: the capture clock is
            # quantized to whole milliseconds before subtracting SQL duration.
            offset =
              event.start ? format("%+.1fms", event.start.round(1) + 0.0).sub(".0ms", "ms") : "?"
            yield(
              "### SQL #{i + 1} q#{event.group.id} | #{offset} #{ms(event.elapsed)}ms#{" cached" if event.cached} | #{markdown_text(event.timer.label)}\n"
            )
            event.frames.each { |frame| yield "At: #{markdown_text(frame)}\n" }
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
