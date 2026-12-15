# frozen_string_literal: true

require "rack/mock"
require "mini_profiler/agent/analysis"

RSpec.describe Rack::MiniProfiler, "#browser_results" do
  before { described_class.reset_config }

  let(:app) { described_class.new(->(_) { raise "unexpected application request" }) }
  let(:storage) { app.config.storage_instance }
  let(:page) do
    described_class::TimerStruct::Page
      .new(Rack::MockRequest.env_for("/books"))
      .tap do |p|
        5.times do |i|
          p.root.add_sql("SELECT '</script>' FROM books WHERE id = #{i}", 1, p, nil, true)
        end
        p[:has_user_viewed] = true
      end
  end
  let(:url) { "/mini-profiler-resources/results?id=#{page[:id]}" }
  let(:xhr) { { "HTTP_X_REQUESTED_WITH" => "XMLHttpRequest" } }
  let(:expected) { [{ "queries" => 5.times.map { |i| [page.root[:id], i] } }] }

  def get(path, headers = {})
    response = Rack::MockRequest.new(app).get(path, headers)
    expect(response.status).to eq(200)
    response.body
  end

  def embedded_json(path)
    JSON.parse(get(path)[%r{<script id="profiler-data" type="application/json">(.*?)</script>}m, 1])
  end

  it "enriches XHR and shared HTML without changing the memory store or raw JSON" do
    storage.save(page)
    original = page.to_storage_json
    raw = JSON.parse(page.to_json)
    expect(raw).not_to have_key("n_plus_one")
    expect(JSON.parse(get(url, xhr))).to eq(raw.merge("n_plus_one" => expected))
    expect(embedded_json(url)).to eq(raw.merge("n_plus_one" => expected))
    expect(JSON.parse(get("#{url}&format=json", xhr))).to eq(raw)
    expect(storage.load(page[:id]).to_storage_json).to eq(original)
  end

  it "works on restored legacy snapshots without count metadata or pipeline flags" do
    hash = JSON.parse(page.to_storage_json)
    hash.delete("sql_count")
    hash.delete("cached_sql_count")
    snapshot = described_class::TimerStruct::Page.from_hash(hash)
    storage.push_snapshot(snapshot, "books", app.config)
    path = "#{url}&group=books"
    expect(embedded_json(path)["n_plus_one"]).to eq(expected)
    expect(JSON.parse(get(path, xhr))["n_plus_one"]).to eq(expected)
    expect(JSON.parse(get("#{path}&format=json"))).not_to have_key("n_plus_one")
  end

  it "omits the key for non-candidates and still serves results when analysis fails" do
    storage.save(page)
    page.root.sql_timings.first[:pipelined] = true
    expect(JSON.parse(get(url, xhr))).not_to have_key("n_plus_one")
    expect(described_class::Agent::SqlShape).to receive(:parse).and_raise("analysis failed")
    expect(embedded_json(url)).to eq(JSON.parse(page.to_json))
  end
end
