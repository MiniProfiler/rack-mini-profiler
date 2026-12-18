# frozen_string_literal: true

require "erb"
require "rack/mock"
require "mini_profiler/agent/analysis"
require "mini_profiler/agent/report"
require "mini_profiler/n_plus_one_detector"

RSpec.describe "Agent analysis performance and equivalence" do
  describe "Rack::MiniProfiler::Agent::Analysis.decode_sql" do
    let(:reference_entities) do
      {
        "&amp;" => "&",
        "&lt;" => "<",
        "&gt;" => ">",
        "&quot;" => '"',
        "&#39;" => "'",
        "&#x27;" => "'",
      }.freeze
    end
    let(:reference_escape) { Regexp.union(reference_entities.keys) }

    def reference_utf8(value)
      text = value.to_s
      text = text.dup.force_encoding(Encoding::UTF_8) if text.encoding == Encoding::BINARY
      return text.valid_encoding? ? text : text.scrub if text.encoding == Encoding::UTF_8
      text.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
    end

    def reference_decode_sql(text)
      utf8 = reference_utf8(text)
      utf8.include?("&") ? utf8.gsub(reference_escape, reference_entities) : utf8
    end

    it "matches the reference implementation on edge cases, malformed entities, and encodings" do
      samples = [
        "",
        nil,
        123,
        :symbol,
        "SELECT id FROM books WHERE id = 1",
        "SELECT &quot;books&quot;.&quot;id&quot; FROM &quot;books&quot; WHERE title = &#39;O&#39;&#39;Brien &amp; Co &lt;1&gt;&#39;",
        "&#39;&#x27;&amp;&lt;&gt;&quot;",
        "&apos;&nbsp;&copy;&trade;&AMP;&LT;&GT;&QUOT;&APOS;&Apos;&aMp;",
        "&#039;&#X27;&#x027;&#x0027;&#65;&#x41;&#38;&#x26;&#0;&#128512;&#x1f600;&#999999999999999;",
        "&amp;quot;&amp;lt;&amp;gt;&amp;amp;&amp;#39;&amp;#x27;&amp;#65;&amp;apos;",
        "& &&; &; &#; &#x; &#39 &#x27 &quot &amp &lt &gt &apos &&#39; &a&amp; &#390; &#x270;",
        "SELECT &quot;a&quot; WHERE x = &#39;&apos;&#65;&amp;quot;&#39; AND y &lt;&gt; &#x27;café 🌍&#x27;",
        "SELECT &quot;a&quot;".encode(Encoding::US_ASCII),
        "SELECT &quot;caf\xE9&quot;".dup.force_encoding(Encoding::ISO_8859_1),
        "SELECT &quot;caf\xC3\xA9&quot; &#39;x&#39;".dup.force_encoding(Encoding::BINARY),
        "SELECT &quot;\xFF\xFE&quot; &#39;x&#39;".dup.force_encoding(Encoding::BINARY),
        "SELECT &quot;\xFF&quot; &#65; &#39;".dup.force_encoding(Encoding::UTF_8),
        "plain \xFF invalid".dup.force_encoding(Encoding::UTF_8),
      ]

      samples.each do |sample|
        expected = reference_decode_sql(sample)
        actual = Rack::MiniProfiler::Agent::Analysis.decode_sql(sample)
        expect(actual).to eq(expected), "Mismatch for #{sample.inspect}"
        expect(actual.encoding).to eq(expected.encoding)
        expect(actual).to be_valid_encoding
      end
    end

    it "matches the reference implementation over 1000 generated entity strings" do
      tokens = [
        "&amp;",
        "&lt;",
        "&gt;",
        "&quot;",
        "&#39;",
        "&#x27;",
        "&apos;",
        "&nbsp;",
        "&AMP;",
        "&QUOT;",
        "&Apos;",
        "&#65;",
        "&#039;",
        "&#X27;",
        "&#x270;",
        "&#390;",
        "&#x41;",
        "&#;",
        "&#39",
        "&quot",
        "&",
        ";",
        "#",
        "amp;",
        "quot;",
        "apos;",
        "39;",
        "x27;",
        "SELECT ",
        " = ",
        "café",
        "🌍",
        "'",
        '"',
      ]

      rng = Random.new(20_261_216)
      1000.times do
        sample = Array.new(rng.rand(1..16)) { tokens[rng.rand(tokens.size)] }.join
        expected = reference_decode_sql(sample)
        actual = Rack::MiniProfiler::Agent::Analysis.decode_sql(sample)
        expect(actual).to eq(expected), "Mismatch for #{sample.inspect}"
        expect(actual.encoding).to eq(Encoding::UTF_8)
      end
    end

    it "round-trips ERB::Util.html_escape for realistic PostgreSQL queries" do
      queries = [
        %(SELECT "authors"."id", "authors"."name" FROM "authors" WHERE "authors"."bio" = 'O''Brien & Co <test>' AND "authors"."rank" >= 5),
        %(SELECT "a"."x" FROM "a" WHERE "a"."y" <> '&#65; &apos; &quot;'),
      ]
      queries.each do |sql|
        escaped = ERB::Util.html_escape(sql)
        expect(Rack::MiniProfiler::Agent::Analysis.decode_sql(escaped)).to eq(sql)
      end
    end
  end

  describe "Rack::MiniProfiler::Agent::SqlShape key-only equivalence" do
    let(:shape_class) { Rack::MiniProfiler::Agent::SqlShape }

    it "matches parse(...).key byte-for-byte on edge cases and corpus queries" do
      corpus = [
        "",
        "   ",
        "-- comment",
        "/* comment */",
        "SELECT 1",
        "SELECT 1;",
        "SELECT 1; -- trailing",
        "SELECT 1; /* trailing */",
        "SELECT 1; /*! 1 */",
        "SELECT 1; /* /* */",
        "SELECT 1; SELECT 2",
        "SELECT 1; ;",
        ";",
        "(SELECT 1;)",
        "((select x));",
        %(SELECT "authors"."id", "authors"."name", "authors"."bio" FROM "authors" WHERE "authors"."id" = 42 AND "authors"."status" = 'active' LIMIT 1),
        %(SELECT "schema"."authors"."id", "authors"."name" FROM "schema"."authors" WHERE "authors"."id" IN (1, 2, 3)),
        %(SELECT "a"."b", "c"."d""e", "f"."g" FROM "t"),
        %(SELECT "a"."b"c, "d"."e"(1) FROM "t"),
        %(SELECT "a"."b\nc", "d" FROM "t"),
        %(SELECT "a"."b\nc""d" FROM "t"),
        %(SELECT "a"."b FROM "t"),
        %(SELECT "a", "b FROM "t"),
        %(SELECT "a"."b"\nFROM "t"\nWHERE "t"."x" = 'hi'),
        "SELECT `a`.`b`, `c`.`d` FROM `t` WHERE `t`.`id` IN (1, 2)",
        "SELECT `a`.`b``c`, `d` FROM `t`",
        "SELECT `a`.`b\nc` FROM `t`",
        "SELECT `a`.`b FROM `t`",
        'SELECT "a""b", `c``d`, "FROM", "名 前" FROM "User"',
        "SELECT * FROM t WHERE x IN (1, 'two') AND y NOT IN (:y)",
        "SELECT * FROM t WHERE x IN (?, ?, $3) AND y NOT IN (-1, +2)",
        "SELECT * FROM t WHERE x IN (1, 2 + 3) AND y IN (1, -x) AND z IN (1, )",
        "SELECT * FROM t WHERE id IN (SELECT a FROM u WHERE x IN (1, 2))",
        "SELECT a, b, c, (SELECT x FROM u WHERE id IN (1)) FROM t WHERE id IN (1,2)",
        "SELECT -1, +2, 1 - 2, 1 + 2, (-1), a = -1, a = + - 1",
        "SELECT x FROM t WHERE a IS NULL AND b IS NOT NULL AND c = NULL AND d = TRUE AND e = FALSE",
        "SELECT '🌍 -- /*', $$it's \\private$$, $body$a $other$ '\nsecret$body$, -12.45e+03, .5, 2 - 1, $12, ?, :id /* private */",
        "UPDATE books SET title = 'x' WHERE id = 1",
        "INSERT INTO archive SELECT * FROM books",
        "SELECT \"a\".\"b\" FROM \"t\" WHERE id = 1".encode(Encoding::US_ASCII),
        "SELECT \"a\".\"b\" FROM \"t\" WHERE id = 1".dup.force_encoding(Encoding::BINARY),
        "SELECT \"caf\xE9\" FROM t".dup.force_encoding(Encoding::ISO_8859_1),
        "SELECT \xFF FROM t".dup.force_encoding(Encoding::UTF_8),
      ]

      corpus.each do |sql|
        [nil, "SELECT", "UPDATE"].each do |only|
          expected = shape_class.parse(sql, only: only)&.key
          actual_parse = shape_class.parse(sql, only: only, key_only: true)
          actual_key = shape_class.key(sql, only: only)
          expect(actual_parse).to eq(expected),
          "key_only mismatch for only=#{only.inspect} sql=#{sql.inspect}"
          expect(actual_key).to eq(expected),
          "key mismatch for only=#{only.inspect} sql=#{sql.inspect}"
          expect(actual_parse.encoding).to eq(Encoding::UTF_8) if actual_parse
        end
      end
    end

    it "matches parse(...).key over 2000 generated SQL strings" do
      fragments = [
        "SELECT",
        "select",
        "UPDATE",
        "INSERT",
        "WITH",
        "FROM",
        "WHERE",
        "AND",
        "OR",
        "IN",
        "in",
        "IS",
        "NOT",
        "NULL",
        "TRUE",
        "FALSE",
        "BETWEEN",
        "users",
        '"users"',
        '"u"."id"',
        '"u"."a", "u"."b"',
        "`u`.`id`",
        "`u`.`a`, `u`.`b`",
        '"a""b"',
        "`c``d`",
        '"a"."b""c"',
        "''",
        "'abc'",
        "e'a''b'",
        "$$hello$$",
        "$t$val$t$",
        "$1",
        ":id",
        "?",
        "0",
        "42",
        "3.14",
        ".5",
        "1.",
        "1e-3",
        "+",
        "-",
        "(",
        ")",
        ",",
        ".",
        "::",
        "=",
        "<>",
        "!=",
        "<=",
        ">=",
        "<",
        ">",
        "||",
        "->",
        "->>",
        ";",
        "/* c */",
        "/*! 1 */",
        "/* /* */",
        "-- comment\n",
        " ",
        "\n",
      ]

      rng = Random.new(99_001)
      2000.times do
        prefix = rng.rand < 0.7 ? "SELECT " : ""
        sep = rng.rand < 0.7 ? " " : ""
        sample =
          prefix + Array.new(rng.rand(1..12)) { fragments[rng.rand(fragments.size)] }.join(sep)
        only = rng.rand < 0.5 ? "SELECT" : nil
        expected = shape_class.parse(sample, only: only)&.key
        actual = shape_class.parse(sample, only: only, key_only: true)
        expect(actual).to eq(expected), "Mismatch for only=#{only.inspect} sample=#{sample.inspect}"
        expect(actual.encoding).to eq(Encoding::UTF_8) if actual
      end
    end
  end

  describe "Analysis.first_frame and grouping edge cases" do
    it "matches Analysis.frames(trace, limit: 1).first across diverse traces" do
      traces = [
        nil,
        "",
        "/gems/activerecord/lib/a.rb:1\n/vendor/foo/b.rb:2\n/usr/lib/ruby/4.0/c.rb:3",
        "/gems/foo/a.rb:1\n/project/app/models/book.rb:42:in `find'\napp/controllers/books.rb:10",
        "sample.rb:15:in `call'\nlib/worker.rb:8",
        "/project/config/initializers/db.rb:9:in `block'",
        "bad \xFF\napp/models/x.rb:3".dup.force_encoding(Encoding::UTF_8),
      ]
      traces.each do |trace|
        expect(Rack::MiniProfiler::Agent::Analysis.first_frame(trace)).to eq(
          Rack::MiniProfiler::Agent::Analysis.frames(trace, limit: 1).first,
        )
      end
    end

    it "preserves group insertion order in NPlusOneDetector when shapes and sites interleave" do
      page = Rack::MiniProfiler::TimerStruct::Page.new(Rack::MockRequest.env_for("/books"))
      root = page.root
      add = ->(sql, frame) do
        rec = root.add_sql(sql, 1, page, nil, true, false, false, round_trips: 0)
        rec[:stack_trace_snippet] = frame
      end

      # Interleave (shape A, site 1), (shape B, site 1), (shape A, site 2)
      5.times do |i|
        add.call("SELECT * FROM a WHERE id = #{i}", "app/a.rb:1")
        add.call("SELECT * FROM b WHERE id = #{i}", "app/b.rb:1")
        add.call("SELECT * FROM a WHERE id = #{i + 10}", "app/a.rb:2")
      end

      detected = Rack::MiniProfiler::NPlusOneDetector.detect(page)
      expect(detected).to eq(
        [
          { queries: [0, 3, 6, 9, 12].map { |idx| [root[:id], idx] } },
          { queries: [1, 4, 7, 10, 13].map { |idx| [root[:id], idx] } },
          { queries: [2, 5, 8, 11, 14].map { |idx| [root[:id], idx] } },
        ],
      )
    end

    it "handles out-of-order and nil start_milliseconds identically in Analysis" do
      page = Rack::MiniProfiler::TimerStruct::Page.new(Rack::MockRequest.env_for("/books"))
      root = page.root
      e1 = root.add_sql("SELECT * FROM t WHERE id IN (1, 2)", 1, page, nil, true)
      e1[:start_milliseconds] = nil
      e2 = root.add_sql("SELECT * FROM t WHERE id IN (1, 2, 3, 4)", 2, page, nil, true)
      e2[:start_milliseconds] = 5.0
      e3 = root.add_sql("SELECT * FROM u WHERE id = 1", 3, page, nil, true)
      e3[:start_milliseconds] = 1.0

      analysis = Rack::MiniProfiler::Agent::Analysis.new(page[:root])
      expect(analysis.events.map(&:start)).to eq([1.0, 5.0, nil])
      # Group 1 is `u` (earliest start), Group 2 is `t` (with arity range [2, 4])
      by_id = analysis.groups.sort_by(&:id)
      expect(by_id.map { |g| g.label(compact: false) }).to eq(
        ["SELECT * FROM u WHERE id = ?", "SELECT * FROM t WHERE id IN (?×2–4)"],
      )
    end
  end

  describe "application stacks and browser findings" do
    let(:analysis_class) { Rack::MiniProfiler::Agent::Analysis }
    let(:page) { Rack::MiniProfiler::TimerStruct::Page.new(Rack::MockRequest.env_for("/books")) }

    it "keeps plugin paths and recognizable Ruby labels but not generated or unsafe suffixes" do
      trace = <<~TRACE
        /gems/active_record/lib/base.rb:1
        /usr/lib/ruby/4.0/net/http.rb:3
        /srv/project/plugins/billing/plugin.rb:7:in `install'
        engines/search/lib/indexer.rb:12:in 'block (2 levels) in Search::Indexer#find'
        app/views/books/index.html.erb:3:in `_app_views_books_index_html_erb___1234567890_1234567890'
        app/models/book.rb:14:in `find' 0xdeadbeef suffix
        app/models/book.rb:15:in `block in #<Class:0xdeadbeef>#find'
        app/models/book.rb:16:in `#{"x" * 300}'
      TRACE
      expect(analysis_class.first_frame(trace)).to eq("plugins/billing/plugin.rb:7")
      expect(analysis_class.frames(trace, labels: true)).to eq(
        [
          "plugins/billing/plugin.rb:7 install",
          "engines/search/lib/indexer.rb:12 block (2 levels) in Search::Indexer#find",
          "app/views/books/index.html.erb:3",
          "app/models/book.rb:14",
          "app/models/book.rb:15",
          "app/models/book.rb:16",
        ],
      )
    end

    it "maps browser refs across timers before sorting, excluding cached and pipelined calls" do
      a = page.root.add_child("a")
      b = page.root.add_child("b")
      7.times do |i|
        timer = i.even? ? a : b
        event =
          timer.add_sql("SELECT * FROM authors WHERE id = #{i}", i, page, nil, true, false, i == 5)
        event[:pipelined] = true if i == 6
        event[:stack_trace_snippet] = "app/models/book.rb:10:in `find'"
        event[:start_milliseconds] = 7 - i
      end
      saved = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(page.to_storage_json)
      [page, saved].each do |capture|
        candidates = Rack::MiniProfiler::NPlusOneDetector.detect(capture)
        analysis = analysis_class.new(capture[:root], candidates: candidates)
        finding = analysis.findings.fetch(0)
        expect(finding.events.map(&:elapsed)).to eq([0, 2, 4, 1, 3])
        expect([finding.elapsed, finding.max]).to eq([10, 4])
        expect(analysis.events.map { |e| e.finding&.number }).to eq([nil, nil, 1, 1, 1, 1, 1])
        expect(analysis.groups.first.count).to eq(7)
      end
    end

    it "rejects missing or mixed refs without renumbering subsequent findings" do
      %w[a b].each { |table| page.root.add_sql("SELECT * FROM #{table}", 1, page, nil, true) }
      id = page.root[:id]
      candidates = [
        { queries: [[id, 99]] },
        { queries: [[id, 0], [id, 1]] },
        { queries: [[id, 1]] },
      ]
      analysis = analysis_class.new(page.root, candidates: candidates)
      expect(analysis.findings.map(&:number)).to eq([3])
    end

    it "sums direct custom command counts across repeated timers, including legacy stats" do
      page.root.add_custom(:redis, 2, page, commands: 5)
      2.times do
        child = page.root.add_child("partial")
        child.add_custom(:redis, 1, page)
        child[:custom_timing_stats][:redis].delete(:count)
      end
      saved = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(page.to_storage_json)
      [page, saved].each do |capture|
        timers = analysis_class.new(capture[:root]).timers
        expect(timers.map { |t| t.custom["redis"] }).to eq(
          [{ count: 5, duration: 2 }, { count: 2, duration: 2 }],
        )
      end
    end
  end
end
