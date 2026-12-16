# frozen_string_literal: true

require "mini_profiler/agent/sql_shape"

RSpec.describe Rack::MiniProfiler::Agent::SqlShape do
  def parse(sql)
    described_class.parse(sql)
  end

  it "recognizes supported commands after comments and parentheses" do
    %w[
      SELECT
      WITH
      INSERT
      UPDATE
      DELETE
      MERGE
      VALUES
      BEGIN
      COMMIT
      ROLLBACK
      SAVEPOINT
      RELEASE
      SET
      SHOW
      PRAGMA
      EXPLAIN
    ].each do |command|
      expect(parse("/* tag */ -- more\n((#{command.downcase} x));").key).to eq("((#{command} x))")
    end
  end

  it "normalizes whitespace, literals and binds without losing casts or predicates" do
    sql = <<~SQL
      select "u" . "id", count( * ) FROM `users` u /* tag */
      left join orgs o ON o.id=u.org_id -- comment
      WHERE u.created_at IS NOT NULL and u.email='it''s private' AND u.id=$1::int
        AND u.active=TRUE AND o.flag IS NULL AND o.name=:name LIMIT 50
    SQL
    shape = parse(sql)
    expect(shape.key).to eq(
      'SELECT "u"."id", count(*) FROM `users` u LEFT JOIN orgs o ON o.id = u.org_id ' \
        "WHERE u.created_at IS NOT NULL AND u.email = ? AND u.id = ?::int AND u.active = ? " \
        "AND o.flag IS NULL AND o.name = ? LIMIT ?",
    )
    expect(shape.label([], compact: false)).to start_with("SELECT u.id, count(*) FROM users u")
    expect(shape.label([], compact: true)).to eq(shape.label([], compact: false))
  end

  it "keeps quoted identifiers distinct and treats their contents as opaque" do
    sql = 'SELECT "a""b", `c``d`, "FROM", "名 前" FROM "User"'
    expect(parse(sql).key).to eq(sql)
    expect(parse(sql).key).not_to eq(parse(sql.sub('"User"', "User")).key)
  end

  it "does not expose strings, dollar strings, log tags or numbers in either label" do
    shape = parse(<<~'SQL')
      SELECT '🌍 -- /*', $$it's \private$$, $body$a $other$ ' --
      secret$body$, -12.45e+03, .5, 2 - 1, $12, ?, :id /* private */
    SQL
    expected = "SELECT ?, ?, ?, ?, ?, ? - ?, ?, ?, ?"
    expect(shape.key).to eq(expected)
    [true, false].each { |compact| expect(shape.label([], compact: compact)).to eq(expected) }
  end

  it "groups only simple lists irrespective of size and renders ranges in order" do
    shape = parse("SELECT * FROM t WHERE x IN (1, 'two') AND y NOT IN (:y)")
    other = parse("SELECT * FROM t WHERE x IN (?, ?, $3) AND y NOT IN (-1, +2)")
    expect(shape.key).to eq("SELECT * FROM t WHERE x IN (?) AND y NOT IN (?)")
    expect(other.key).to eq(shape.key)
    expect(shape.arities).to eq([2, 1])
    expect(other.arities).to eq([3, 2])
    expect(shape.label([[2, 10], [1, 1]], compact: false)).to eq(
      "SELECT * FROM t WHERE x IN (?×2–10) AND y NOT IN (?×1)",
    )
  end

  it "does not merge expressions, casts or subqueries into lists" do
    keys =
      [
        "1",
        "1, 2 + 3",
        "1::int",
        "lower(?)",
        "SELECT a FROM u",
        "SELECT b FROM u",
        "SELECT a FROM u WHERE x IN (1, 2)",
      ].map { |list| parse("SELECT * FROM t WHERE id IN (#{list})").key }
    expect(keys.uniq).to eq(keys)
    expect(keys.last).to end_with("IN (SELECT a FROM u WHERE x IN (?))")
  end

  it "compacts wide projections only for display, respecting nested FROM and list positions" do
    shape = parse("SELECT a, b, c, (SELECT x FROM u WHERE id IN (1)) FROM t WHERE id IN (1,2)")
    ranges = [[1, 1], [2, 4]]
    expect(shape.label(ranges, compact: true)).to eq("SELECT … FROM t WHERE id IN (?×2–4)")
    expect(shape.label(ranges, compact: false)).to eq(
      "SELECT a, b, c, (SELECT x FROM u WHERE id IN (?×1)) FROM t WHERE id IN (?×2–4)",
    )
    expect(shape.key).to start_with("SELECT a, b, c, (SELECT x FROM u")
  end

  it "falls back on unsupported, ambiguous or incomplete tokens" do
    [
      "",
      "-- comment",
      "CACHE users",
      "SELECT 'open",
      'SELECT "open',
      "SELECT `open",
      "SELECT $$open",
      "SELECT $tag$open$$",
      "SELECT /* open",
      "SELECT /* /* */ secret */",
      "SELECT 'unsafe\\'secret'",
      "SELECT 1; SELECT 2",
      "SELECT (1",
      "SELECT 1)",
      "SELECT 123abc",
      "SELECT 0xdeadbeef",
      "SELECT @unsupported",
    ].each { |sql| expect(parse(sql)).to be_nil, sql }
  end

  it "handles long lists without recursion" do
    shape = parse("SELECT * FROM t WHERE id IN (#{(["42"] * 10_000).join(",")})")
    expect(shape.arities).to eq([10_000])
    expect(shape.key).to end_with("IN (?)")
  end

  it "groups the four distinct sleep statements in the stored website capture" do
    raw = File.read(File.expand_path("../../../../website/data.json", __dir__))
    page = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(raw)
    timers = [page[:root]]
    statements =
      timers.flat_map do |timer|
        timers.concat(timer[:children])
        timer[:sql_timings].map { |sql| CGI.unescapeHTML(sql[:formatted_command_string]) }
      end
    expect(statements.size).to eq(100)
    groups = statements.group_by { |sql| parse(sql)&.key }
    expect(groups).not_to have_key(nil)
    sleeps = groups.fetch("SELECT pg_sleep(?)")
    expect(sleeps.size).to eq(4)
    expect(sleeps.uniq.size).to eq(4)
  end

  it "handles prefixed strings, comments, operators, numbers, and case-insensitive keywords" do
    expect(
      parse(
        "/* \ */ /**/ /* a */ /* b */ Select e'a''b', E'', n'c', N'd', x'1f', X'2a', b'01', B'10', ''''",
      ).key,
    ).to eq("SELECT ?, ?, ?, ?, ?, ?, ?, ?, ?")
    expect(
      parse(
        "SELECT data->'a'->>'b', a || b, 1., 1.e2, 1.e+2, -.5, +.5, .5e+1, 2 + -1, " \
          "a BETWEEN -1 AND -2, (-1, +2), a <> -1, a != -1, a <= -1, a >= -1, a < -1, a > -1",
      ).key,
    ).to eq(
      "SELECT data -> ? ->> ?, a || b, ?, ?, ?, ?, ?, ?, ? + - ?, " \
        "a BETWEEN ? AND ?, (?, ?), a <> ?, a != ?, a <= ?, a >= ?, a < ?, a > ?",
    )
    expect(
      parse(
        "SELECT .5.6, :123, :_foo, $tag_1$x$tag_1$, \"\", ``, \"a£b\", \"a\"\"\", \"fn\"(1), `fn`(1)",
      ).key,
    ).to eq('SELECT.?, ?, ?, ?, "", ``, "a£b", "a""", "fn"(?), `fn`(?)')
    expect(
      parse(
        "Select a Is Null, b is not null, c NOT NULL, d IS NOT TRUE, False, Null; -- end\r",
      ).key,
    ).to eq("SELECT a IS NULL, b IS NOT NULL, c NOT ?, d IS NOT ?, ?, ?")
    expect(parse("() SELECT 1; /* trailing */ -- comment").key).to eq("() SELECT ?")
    expect(described_class.parse("UPDATE t SET x = 1", only: "SELECT")).to be_nil
    expect(described_class.parse("/* c */ ((select 1))", only: "SELECT").key).to eq("((SELECT ?))")
  end

  it "rejects malformed comments, semicolons, literals, params, operators, and control chars" do
    [
      "SELECT /*! 1 */",
      "SELECT /*/",
      "SELECT /*/*/",
      "SELECT /* a /*/",
      "SELECT 1; /* unclosed",
      "SELECT 1; ;",
      "(SELECT 1;)",
      ";",
      "; SELECT 1",
      "SELECT e'open",
      "SELECT e'a\\'b'",
      "SELECT '''",
      "SELECT .5e+",
      "SELECT 1.e+",
      "SELECT 1.2.",
      "SELECT 1..2",
      "SELECT 1e2.3",
      "SELECT 1e",
      "SELECT 1$",
      "SELECT 1_000",
      "SELECT $1a",
      "SELECT $1$",
      "SELECT $",
      "SELECT $$",
      "SELECT :",
      "SELECT :::",
      "SELECT !x",
      "SELECT a | b",
      "SELECT \"a\tb\"",
      "SELECT \"a\x7fb\"",
      "SELECT \"a\u0085b\"",
      'SELECT "a\\b"',
      'SELECT "a""',
      "SELECT `a\tb`",
      "SELECT `a\u0080b`",
      "SELECT \"bad\xFF\"",
      "SELECT 1 -- \xFF".b.force_encoding(Encoding::US_ASCII),
      "SELECT '\xFF'".b.force_encoding(Encoding::US_ASCII),
      "SELECT \"\xFF\"".b.force_encoding(Encoding::US_ASCII),
      "SELECT \"c1\x85\"".b.force_encoding(Encoding::ISO_8859_1),
    ].each { |sql| expect(parse(sql)).to be_nil, sql }
  end

  it "handles legacy ASCII-compatible and BINARY encodings safely without misreading trail bytes" do
    # Shift_JIS 0x81 0x5C is U+2015 HORIZONTAL BAR; its trail byte is 0x5C ('\\').
    sjis = "SELECT '\u2015' FROM users".encode(Encoding::Shift_JIS)
    expect(parse(sjis).key).to eq("SELECT ? FROM users")

    latin1 = "SELECT \"caf\xE9\" FROM users".b.force_encoding(Encoding::ISO_8859_1)
    expect(parse(latin1).key).to eq('SELECT "café" FROM users')

    binary_utf8 = "SELECT \"caf\xC3\xA9\" FROM users WHERE id IN (1, 2)".b
    shape = parse(binary_utf8)
    expect(shape.key).to eq('SELECT "café" FROM users WHERE id IN (?)')
    expect(shape.key.encoding).to eq(Encoding::UTF_8)
    expect(shape.label([[2, 2]], compact: true)).to eq('SELECT "café" FROM users WHERE id IN (?×2)')
  end

  it "matches the reference StringScanner lexer across a generated SQL corpus" do
    require "strscan"

    reference_parse =
      lambda do |sql, only: nil|
        scanner = StringScanner.new(sql)
        tokens = []
        depth = 0
        command = nil
        until scanner.eos?
          next if scanner.skip(/\s+|--[^\r\n]*/)
          if scanner.skip(%r{/\*})
            if scanner.check(/!/) || !scanner.skip_until(%r{/\*|\*/}) || scanner.matched != "*/"
              return nil
            end
            next
          end
          return nil if tokens.last == ";"

          token =
            if scanner.skip(/[eEnNxXbB]?'(?:[^'\\]++|'')*+'/)
              "?"
            elsif (delimiter = scanner.scan(/\$(?:[a-zA-Z_]\w*)?\$/))
              close = scanner.string.byteindex(delimiter, scanner.pos)
              return nil unless close
              scanner.pos = close + delimiter.bytesize
              "?"
            elsif scanner.skip(/\$\d++(?![\w$])|:\w+|\?/)
              "?"
            elsif scanner.skip(/(?:\d++(?:\.\d*+)?|\.\d++)(?:[eE][+-]?\d++)?+(?![\w$.])/)
              if %w[+ -].include?(tokens.last) &&
                   %w[( , = <> != < > <= >= SELECT BETWEEN AND].include?(tokens[-2])
                tokens.pop
              end
              "?"
            elsif (word = scanner.scan(/[a-zA-Z_][\w$]*/))
              upper = word.upcase
              if %w[TRUE FALSE NULL].include?(upper)
                if upper == "NULL" && (tokens.last == "IS" || tokens.last(2) == %w[IS NOT])
                  "NULL"
                else
                  "?"
                end
              else
                described_class::KEYWORDS.include?(upper) ? upper : word
              end
            else
              scanner.scan(/"(?:[^"\\[:cntrl:]]|"")*+"|`(?:[^`\\[:cntrl:]]|``)*+`/) ||
                scanner.scan(%r{::|<>|!=|<=|>=|\|\||->>?|[(),.;=<>+*/%\-]})
            end
          return nil unless token

          if token == "("
            depth += 1
          elsif token == ")"
            depth -= 1
            return nil if depth < 0
          elsif token == ";"
            return nil if depth.nonzero?
          elsif !command
            command = token if described_class::COMMANDS.include?(token)
            return nil unless command
            return nil if only && command != only
          end
          tokens << token
        end
        tokens.pop if tokens.last == ";"
        described_class.new(tokens) if command && depth.zero?
      end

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
      "IS",
      "NOT",
      "NULL",
      "TRUE",
      "FALSE",
      "BETWEEN",
      "users",
      '"users"',
      "`users`",
      '"a""b"',
      "''",
      "'abc'",
      "e'a''b'",
      "E'x'",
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
    ]

    rng = Random.new(42)
    250.times do
      prefix = rng.rand < 0.7 ? "SELECT " : ""
      sample = prefix + Array.new(rng.rand(1..12)) { fragments[rng.rand(fragments.size)] }.join(" ")
      expected = reference_parse.call(sample)
      actual = parse(sample)
      if expected.nil?
        expect(actual).to be_nil, "Expected nil for #{sample.inspect}, got #{actual&.key.inspect}"
      else
        expect(actual&.key).to eq(expected.key), "Key mismatch for #{sample.inspect}"
        expect(actual&.arities).to eq(expected.arities), "Arities mismatch for #{sample.inspect}"
      end
    end
  end
end
