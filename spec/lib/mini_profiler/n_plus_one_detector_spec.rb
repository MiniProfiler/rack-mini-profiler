# frozen_string_literal: true

require "mini_profiler/n_plus_one_detector"
require "mini_profiler/agent/analysis"

RSpec.describe Rack::MiniProfiler::NPlusOneDetector do
  let(:page) { Rack::MiniProfiler::TimerStruct::Page.new(Rack::MockRequest.env_for("/books")) }
  let(:root) { page.root }

  def query(timer, text = "SELECT * FROM books WHERE id = ?", frame: nil, cached: false)
    sql = timer.add_sql(text, 1, page, nil, true, false, cached, round_trips: 0)
    sql[:stack_trace_snippet] = frame
    sql
  end

  it "groups five uncached local reads, excluding cached, pipelined, redacted and other shapes" do
    4.times { |i| query(root, "/* tag */ select * from books where id = #{i}") }
    query(root, cached: true)
    query(root)[:pipelined] = true
    query(root, nil)
    query(root, "SELECT * FROM books WHERE author_id = ?")
    expect(described_class.detect(page)).to be_empty
    query(root)
    expect(page[:db_round_trips]).to eq(0)
    expect(described_class.detect(page)).to eq(
      [{ queries: [0, 1, 2, 3, 8].map { |i| [root[:id], i] } }],
    )
  end

  it "ignores writes, unparsed statements, and commands containing nested SELECTs" do
    5.times do
      query(root, "UPDATE books SET title = ?")
      query(root, "SELECT $$unclosed")
      query(root, "INSERT INTO archive SELECT * FROM books")
    end
    expect(described_class.detect(page)).to be_empty
  end

  it "uses the first application frame across timers and keeps direct indices despite out-of-order starts" do
    refs =
      5.times.map do |i|
        child = root.add_child("child #{i}")
        i.times { query(child, frame: "app/models/book.rb:#{i}") }
        trace = "/gems/lib/db.rb:#{i}\n/project/app/models/book.rb:42:in find\napp/caller.rb:#{i}"
        sql = query(child, %(SELECT "id" FROM books WHERE title = 'A&B #{i}'), frame: trace)
        sql[:start_milliseconds] = 5 - i
        [child[:id], i]
      end
    expect(described_class.detect(page)).to eq([{ queries: refs }])
  end

  it "separates call sites even on a single timer" do
    6.times { |i| query(root, frame: "app/models/book.rb:#{i % 2}") }
    expect(described_class.detect(page)).to be_empty
  end

  it "falls back to the entire path of timer names, not the leaf name or timer id" do
    a = root.add_child("a")
    b = root.add_child("b")
    refs =
      4.times.map do
        child = a.add_child("render")
        query(child, frame: "/vendor/lib/a.rb:4")
        [child[:id], 0]
      end
    query(b.add_child("render"))
    expect(described_class.detect(page)).to be_empty
    last = a.add_child("render")
    query(last)
    expect(described_class.detect(page)).to eq([{ queries: refs + [[last[:id], 0]] }])
  end

  it "skips analysis below threshold or beyond the event budget" do
    expect(Rack::MiniProfiler::Agent::SqlShape).not_to receive(:parse)
    4.times { query(root) }
    expect(described_class.detect(page)).to be_nil
    stub_const("Rack::MiniProfiler::NPlusOneDetector::MAX_EVENTS", 4)
    query(root)
    expect(described_class.detect(page)).to be_nil
  end

  it "bounds SQL and trace bytes and discards partial groups" do
    5.times { query(root) }
    query(root, frame: "x" * (described_class::MAX_FIELD_BYTES + 1))
    expect(described_class.detect(page)).to be_nil
    stub_const("Rack::MiniProfiler::NPlusOneDetector::MAX_BYTES", 10)
    expect(Rack::MiniProfiler::Agent::SqlShape).not_to receive(:parse)
    expect(described_class.detect(page)).to be_nil
  end

  it "keeps plugin and engine call sites distinct despite identical paths inside them" do
    4.times { query(root, frame: "plugins/alpha/plugin.rb:5:in `call'") }
    query(root, frame: "plugins/beta/plugin.rb:5:in `call'")
    query(root, frame: "engines/alpha/lib/query.rb:9:in 'call'")
    expect(described_class.detect(page)).to be_empty
    query(root, frame: "plugins/alpha/plugin.rb:5:in `call'")
    expect(described_class.detect(page)).to eq(
      [{ queries: [0, 1, 2, 3, 6].map { |i| [root[:id], i] } }],
    )
  end
end
