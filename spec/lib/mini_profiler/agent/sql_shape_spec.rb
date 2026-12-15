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
end
