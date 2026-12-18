# frozen_string_literal: true

require "mini_profiler/agent/report"

RSpec.describe Rack::MiniProfiler::Agent::Report do
  let(:page) do
    Rack::MiniProfiler::TimerStruct::Page
      .new("REQUEST_METHOD" => "GET", "PATH_INFO" => "/books", "QUERY_STRING" => "key=private")
      .tap do |p|
        p[:response_status] = 200
        p.root.record_time(120)
      end
  end

  def report(mode = "default", capture: page, more: nil, limit: 32 * 1024 * 1024)
    described_class.new(capture, detail: mode, more: more).body(max_bytes: limit)&.to_a&.join
  end

  def record(sql, timer: page.root, start: 0, ms: 1, cached: false, frame: nil)
    event = timer.add_sql(sql, ms, page, nil, true, false, cached)
    event[:start_milliseconds] = start
    event[:stack_trace_snippet] = frame
    event
  end

  it "groups repeated partials by path, ranks self time, and reports direct SQL only" do
    render = page.root.add_child("Rendering: books/index")
    2.times do |i|
      partial = render.add_child("Rendering: books/_book")
      partial.record_time(50)
      record(
        "SELECT id FROM authors WHERE id = #{i}",
        timer: partial,
        start: 4 + i,
        ms: 3,
        cached: i == 1,
        frame: "/home/dev/gems/foo/lib/orm.rb:33\napp/views/books/_book.erb:14:in `render'\n",
      )
    end
    render.record_time(110)
    page.root.record_time(120)
    page.root.add_custom(:redis, 2, page)
    expect(report).to eq(<<~TEXT)
      GET /books 200 120ms | SQL 2x 6ms (1 cached, 1 round trip) | redis 1x 2ms (1 round trip)

      ## Timers (self/total ms)
      - books/index > books/_book 2x 100/100 (SQL 2x 6ms)
      - request 10/120 (redis 1x 2ms)
      - books/index 10/110

      ## SQL
      - q1 2x 6ms max 3ms (1 cached) SELECT id FROM authors WHERE id = ?
        app/views/books/_book.erb:14 render
    TEXT
    saved = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(page.to_storage_json)
    %w[summary default high].each do |mode|
      expect(report(mode, capture: saved)).to eq(report(mode))
    end
  end

  it "assigns groups in start order, not traversal or cost order, and tracks varying list sizes and sites" do
    child = page.root.add_child("child")
    child.record_time(10)
    record("SELECT a,b,c,d FROM t WHERE id IN (1,2)", start: 10, frame: "lib/t.rb:4")
    record("SELECT b FROM t", timer: child, start: 0, frame: "lib/b.rb:3")
    2.times do
      record("SELECT a,b,c,d FROM t WHERE id IN (1,2,3)", start: 12, frame: "app/models/t.rb:3")
    end
    expect(report("summary")).to include(
      "q2 3x 3ms max 1ms SELECT … FROM t WHERE id IN (?×2–3)\n  app/models/t.rb:3 (+1 chain)",
    )
    expect(report).to include(
      "SELECT a, b, c, d FROM t WHERE id IN (?×2–3)\n  2x app/models/t.rb:3\n  1x lib/t.rb:4",
    )
    expect(report("high").scan(/^### SQL (\d+) (q\d+)/)).to eq(
      [%w[1 q1], %w[2 q2], %w[3 q2], %w[4 q2]],
    )
  end

  it "includes every complete raw statement once per execution in high only, preserving entities, comments and binds" do
    sql =
      "SELECT '&quot;' AS name, $1, '#{"é" * 5000}'\r\nFROM users /* note\n### SQL forged\n``` */"
    2.times do |i|
      event =
        record(
          sql,
          start: i,
          cached: i == 1,
          frame: "app/a.rb:1\nlib/b.rb:2\nlib/c.rb:3\nlib/d.rb:4",
        )
      event[:parameters] = [%w[name private-bind]]
    end
    expect(report).not_to include("&quot;", "private-bind", "forged", "é")
    text = report("high")
    expect(text.scan(/^### SQL /).size).to eq(2)
    expect(text.scan(sql.gsub("\r\n", "\n").gsub("\n", "\n    ")).size).to eq(2)
    expect(text).to include("1ms cached", "At: lib/c.rb:3", "At: lib/d.rb:4")
    expect(text).not_to include("private-bind")
    expect(report("high", limit: text.bytesize)).to eq(text)
    expect(report("high", limit: text.bytesize - 1)).to be_nil
  end

  it "does not group unrelated missing statements, leak unparsed commands, or invent SQL" do
    record(nil, frame: "app/a.rb:1")
    record(nil, frame: "app/b.rb:2")
    record("not SQL: sensitive")
    expect(report.scan("unavailable").size).to eq(2)
    expect(report).to include("unparsed")
    expect(report).not_to include("sensitive")
    expect(report("high")).to include("3 events, 1 statement, 2 unavailable", "not SQL: sensitive")
    expect(report("high").scan("SQL unavailable (redacted or not captured)").size).to eq(2)
  end

  it "omits outbound query strings from timer names and SQL fallbacks in every mode" do
    call = page.root.add_child("Net::HTTP GET /catalog?api_key=not-public")
    call.record_time(12)
    record("SELECT title FROM books", timer: call)
    %w[summary default high].each do |mode|
      text = report(mode)
      expect(text).to include("Net::HTTP GET /catalog")
      expect(text).not_to include("not-public")
    end
  end

  it "limits and sanitizes a shared headline and preserves custom totals in the detailed file" do
    page[:request_path] = "/test\n#{"界" * 700}?token=private"
    page.root.add_child("child\r\n### SQL fake").record_time(121)
    page.root.record_time(120)
    60.times { |i| page.root.add_custom("custom#{i}", 1, page) }
    record("SELECT '\e[31m\r'\nFROM a")
    full = report("high")
    line = full.lines.first
    expect(line.bytesize).to be <= 512
    expect(line).to include("SQL 1x", "+60 types")
    expect(report.lines.first).to eq(line)
    expect(report("summary").lines.first).to eq(line)
    expect(full).to include("custom59 1x 1ms", "[overlap]", '\\x1b[31m\\x0d')
    expect(full).not_to include("token=", "\r", "\e", "\n### SQL fake")
    expect(full).to be_valid_encoding
  end

  it "renders captured metadata as literal Markdown text in every mode" do
    page[:request_method] = "> GET"
    page[:request_path] = "/<probe>/![image](//example.test)?private=query"
    page.root.add_custom(
      "# custom [link](//example.test) https://example.test a@example.test",
      2,
      page,
    )
    timer = page.root.add_child("1. `label`\u2028### forged")
    timer.record_time(20)
    page.root.add_custom(
      "<!-- x <?php <https://example.test> <1@localhost> <=$@example.test> a <= b <> c <@ d <-> e",
      1,
      page,
    )
    sql = 'SELECT * FROM "<probe>[table](//example.test)"'
    record(sql, timer: timer, frame: "app/[frame](//example.test)<probe>.rb:12")
    record("SELECT id FROM books", timer: timer)

    %w[summary default high].each do |mode|
      text = report(mode)
      expect(text.lines.first).to start_with("&#62; GET /&#60;probe>/!&#91;image&#93;")
      expect(text).to include(
        "- 1&#46; &#96;label&#96; &#35;## forged",
        "&#35; custom &#91;link&#93;(//example.test)",
        "https&#58;//example.test a&#64;&#8203;example.test",
        'SELECT * FROM "&#60;probe>&#91;table&#93;(//example.test)"',
        "&#60;!-- x &#60;?php &#60;https&#58;//example.test> &#60;1@localhost> &#60;=$@example.test> a <= b <> c <@ d <-> e",
      )
      expect(text).not_to include("private=query", "\u2028", "\n### forged")
      frame = "app/&#91;frame&#93;(//example.test)&#60;probe>.rb:12"
      if mode == "high"
        expect(text).to include("At: #{frame}", "\n    #{sql}\n")
        expect(text).to match(/^### SQL 1 .* \| 1&#46; &#96;label&#96; &#35;## forged$/)
      else
        expect(text).to include("  #{frame}", "  1&#46; &#96;label&#96; &#35;## forged\n")
        expect(text).not_to include("<probe>", "![image]", "[table]", "[frame]", "[link]")
      end
    end
  end

  it "keeps Markdown-safe headlines within the byte budget after escaping and clipping" do
    page[:request_method] = "METHOD<b>\x00" + "界" * 20
    page[:request_path] = "/" + "[</界]" * 600 + "?private=query"
    headlines = %w[summary default high].map { |mode| report(mode).lines.first }
    expect(headlines.uniq.size).to eq(1)
    expect(headlines.first).to be_valid_encoding
    expect(headlines.first.bytesize).to be <= 512
    expect(headlines.first).to include("…", "SQL 0x")
    expect(headlines.first).not_to include("<", "[", "]", "private=query")
  end

  it "visibly escapes Unicode line separators inside streamed and byte-counted SQL" do
    record("SELECT 'a\u2028### SQL forged\u2029<probe>'\r\n\t-- ```\r")
    renderer = described_class.new(page, detail: "high")
    body = renderer.body(max_bytes: 32 * 1024 * 1024)
    expect(body).to be_a(Enumerator)
    text = body.to_a.join
    expect(text.scan(/^### SQL /).size).to eq(1)
    expect(text).to include(
      "    SELECT 'a\\u2028### SQL forged\\u2029<probe>'\n    \t-- ```\\x0d\n",
    )
    expect(text).not_to include("\u2028", "\u2029", "\r")
    expect(renderer.body(max_bytes: text.bytesize).to_a.join).to eq(text)
    expect(renderer.body(max_bytes: text.bytesize - 1)).to be_nil
  end

  it "builds high-detail chunks in a single pass over detailed" do
    3.times { |i| record("SELECT * FROM books WHERE id = #{i}", start: i, frame: "app/a.rb:1") }
    renderer = described_class.new(page, detail: "high")
    expect(renderer).to receive(:detailed).once.and_call_original
    body = renderer.body(max_bytes: 32 * 1024 * 1024)
    expect(body).to be_a(Enumerator)
    text = body.to_a.join
    expect(text.scan(/^### SQL /).size).to eq(3)
  end

  it "keeps cheap repetitions and hot groups despite a large tail of distinct shapes and paths" do
    12.times { record("SELECT x FROM repeated", ms: 0.001) }
    50.times { record("SELECT x FROM cached", cached: true, ms: 0.001) }
    360.times do |i|
      record("SELECT a FROM table#{i}", ms: 2, frame: "app/models/model#{i}.rb:42")
      page.root.add_child("timer #{i} #{"界" * 50}").record_time(1)
    end
    record("SELECT a FROM slow WHERE #{"x" * 60_000} = 1", ms: 100)
    { "summary" => 3072, "default" => 24_576 }.each do |mode, limit|
      text = report(mode, more: "/results?id=test&detail=high")
      expect(text.bytesize).to be <= limit
      expect(text).to be_valid_encoding
      expect(text).to include(
        "FROM repeated",
        "FROM slow",
        "more timers:",
        "more groups:",
        "More: /results?",
      )
      shown = text.scan(/^- q\d+ (\d+)x /).flatten.sum(&:to_i)
      expect(shown + text[/more groups: (\d+) calls/, 1].to_i).to eq(page[:sql_count])
    end
  end

  it "handles the legacy Discourse recording without disclosing the root URL" do
    capture =
      Rack::MiniProfiler::TimerStruct::Page.from_storage_json(File.read("website/data.json"))
    summary = report("summary", capture: capture)
    expect(summary).to start_with("? ? ? 2562.2ms | SQL 100x 1007.4ms")
    expect(summary).to include("4x 902.8ms max 501.1ms SELECT pg_sleep(?)")
    expect(summary).not_to include("localhost")
    full = report("high", capture: capture)
    expect(full.scan(/^### SQL /).size).to eq(100)
    expect(full.scan(/^    SELECT pg_sleep\(([^)]+)\)/).flatten.sort).to eq(%w[0.04 0.06 0.3 0.5])
  end

  it "renders a full-group N+1 once and limits caller depth and high frames" do
    trace = (1..13).map { |i| "app/frame#{i}.rb:#{i}:in `step#{i}'" }.join("\n")
    5.times { |i| record("SELECT * FROM authors WHERE id = #{i}", frame: trace) }
    page.root.record_time(50)
    summary = report("summary")
    expect(summary).to include(
      "## Possible N+1s",
      "- q1 5x 5ms max 1ms SELECT * FROM authors WHERE id = ?",
      "  #1 in request\n    app/frame1.rb:1 step1 > app/frame2.rb:2 step2",
      "(+9 frames)",
    )
    expect(summary.scan(/q1 5x/).size).to eq(1)
    expect(report).to include("app/frame7.rb:7 step7", "(+3 frames)")
    high = report("high")
    expect(high).to include("### SQL 1 q1 |", " | Possible N+1 #1\n", "At: app/frame7.rb:7 step7")
    expect(high).to include("At: … (+1 more frame)")
    expect(high).not_to include("At: app/frame13.rb:13 step13")
  end

  it "promotes candidate subsets with timers and ranked chains and separates other events" do
    shared = "app/row.rb:8:in `row'"
    3.times do |i|
      record("SELECT * FROM authors WHERE id = #{i}", frame: "#{shared}\napp/a.rb:1:in `first'")
    end
    2.times do |i|
      record(
        "SELECT * FROM authors WHERE id = #{i + 10}",
        frame: "#{shared}\napp/b.rb:2:in `second'",
      )
    end
    2.times { record("SELECT * FROM authors WHERE id = 20", cached: true, frame: "app/cache.rb:3") }
    pipelined = record("SELECT * FROM authors WHERE id = 22", frame: "app/pipe.rb:4")
    pipelined[:pipelined] = true
    5.times { record("SELECT * FROM authors WHERE id = ?", ms: 2, frame: "app/another.rb:4") }
    page.root.record_time(20)
    text = report
    flagged = text[/## Possible N\+1s\n(.*?)(?=\n## |\nMore:|\z)/m, 1]
    expect(flagged).to include(
      "- q1 13x 18ms max 2ms (2 cached) SELECT * FROM authors WHERE id = ?",
      "#1 5x 5ms max 1ms in request",
      "3x app/row.rb:8 row\n      app/a.rb:1 first",
      "2x app/row.rb:8 row\n      app/b.rb:2 second",
      "#2 5x 10ms max 2ms in request",
      "Other: 3x 3ms",
    )
    expect(text.scan(/^- q1 /).size).to eq(1)
    expect(text).not_to include("## SQL")
    headers = report("high").lines.grep(/^### SQL /)
    expect(headers.grep(/Possible N\+1 #1/).size).to eq(5)
    expect(headers.grep(/Possible N\+1 #2/).size).to eq(5)
    expect(headers[5..7].join).not_to include("Possible N+1")
  end

  it "does not mistake a skipped detector pass for a clean recording" do
    5.times { record("SELECT * FROM authors WHERE id = ?") }
    stub_const("Rack::MiniProfiler::NPlusOneDetector::MAX_EVENTS", 4)
    %w[summary default high].each do |mode|
      expect(report(mode)).to include("N+1 analysis unavailable", "No application frames")
    end
  end

  it "reserves priority rows and findings, links More, and reports exact omissions within byte caps" do
    5.times do |i|
      record("SELECT * FROM flagged WHERE id = #{i}", start: i, frame: "app/f.rb:1:in `show'")
    end
    80.times do |i|
      record("SELECT * FROM tail#{i} WHERE x = #{i}", ms: 0.01, frame: "app/tail.rb:#{i}")
    end
    2.times { record("SELECT * FROM repeated WHERE id = ?", ms: 0.001, frame: "app/r.rb:1") }
    page.root.record_time(50)
    more = "/mini-profiler-resources/results?id=#{"a" * 40}&format=md&detail=high"
    { "summary" => 3072, "default" => 24_576 }.each do |mode, limit|
      text = report(mode, more: more)
      expect(text.bytesize).to be <= limit
      expect(text).to be_valid_encoding
      expect(text).to include("## Possible N+1s", "SELECT * FROM flagged WHERE id = ?")
      expect(text).to include("SELECT * FROM repeated WHERE id = ?", "More: #{more}")
      expect(text).not_to include("SELECT * FROM tail79")
      shown = text.scan(/^- q\d+ (\d+)x /).flatten.sum(&:to_i)
      expect(shown + text[/more groups: (\d+) calls/, 1].to_i).to eq(page[:sql_count])
    end
  end

  it "reserves a caller per displayed warning before spending the row on long timer names" do
    timer = page.root.add_child("n" * 120)
    timer.record_time(50)
    %w[app/a.rb:1 app/b.rb:1].each do |frame|
      5.times do |i|
        record("SELECT * FROM #{"t" * 90} WHERE id = #{i}", timer: timer, frame: frame)
      end
    end
    summary = report("summary")
    expect(summary).to match(%r{^  #1 .*\n    app/a\.rb:1$})
    expect(summary).to match(%r{^  #2 .*\n    app/b\.rb:1$})
  end

  it "reserves the first warning alongside the hottest and most repeated rows before More" do
    record("SELECT * FROM slow", ms: 100)
    10.times { record("UPDATE many SET x = 1") }
    5.times { |i| record("SELECT * FROM authors WHERE id = #{i}", frame: "app/a.rb:1") }
    [2420, 2600].each do |size|
      summary = report("summary", more: "/" + "a" * size)
      expect(summary.bytesize).to be <= 3072
      expect(summary).to include("SELECT * FROM slow", "UPDATE many", "SELECT * FROM authors")
      expect(summary).to include("  #1 in request\n    app/a.rb:1")
    end
  end

  it "reconciles omitted warnings and both SQL sections under the byte caps" do
    page[:request_path] = "/#{"界" * 300}"
    80.times do |i|
      5.times do |j|
        record("SELECT * FROM flagged#{i}_#{"f" * 300} WHERE id = #{j}", frame: "app/f.rb:#{i}")
      end
      2.times { record("SELECT * FROM ordinary#{i}") }
    end
    more = "/results?id=#{"a" * 300}&detail=high"
    { "summary" => 3072, "default" => 24_576 }.each do |mode, limit|
      text = report(mode, more: more)
      expect(text.bytesize).to be <= limit
      expect(text).to be_valid_encoding
      expect(text).to include("No application frames for", "More: #{more}")
      shown = text.scan(/^- q\d+ (\d+)x /).flatten.sum(&:to_i)
      omitted = text.scan(/^- \d+ more groups?: (\d+) calls?,/).flatten.map(&:to_i)
      expect(omitted.size).to eq(2)
      expect(shown + omitted.sum).to eq(page[:sql_count])
      warnings = 80 - text.scan(/^  #\d+ /).size
      expect(text).to include("- #{warnings} more findings: #{warnings * 5} matching calls")
    end
  end

  it "counts omitted warnings within one SQL group without dropping earlier callers" do
    40.times do |i|
      5.times { |j| record("SELECT * FROM authors WHERE id = #{j}", frame: "app/site#{i}.rb:1") }
    end
    %w[summary default].each do |mode|
      text = report(mode)
      shown = text.scan(/^  #\d+ /).size
      expect(shown).to be_between(1, 38)
      expect(text.scan(%r{^    app/site\d+\.rb:1$}).size).to eq(shown)
      expect(text).to include("  +#{40 - shown} findings: #{(40 - shown) * 5} calls")
    end
  end
end
