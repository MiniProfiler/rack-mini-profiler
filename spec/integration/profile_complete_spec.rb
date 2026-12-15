# frozen_string_literal: true

require "logger"
require "rack/mock"

describe Rack::MiniProfiler, "#on_profile_complete" do
  before do
    described_class.reset_config
    config.storage_failure = ->(error) { raise error }
  end

  after { described_class.reset_config }

  let(:config) { described_class.config }
  let(:summaries) { [] }
  let(:inner_app) do
    lambda do |env|
      described_class.authorize_request if env["PATH_INFO"] == "/admin"
      case env["PATH_INFO"]
      when "/api/items"
        [422, { Rack::CONTENT_TYPE => "application/json" }, ['{"error":"invalid"}']]
      when "/discard"
        described_class.discard_results
        [200, { Rack::CONTENT_TYPE => "text/html" }, ["<body>discarded</body>"]]
      else
        described_class.record_sql("SELECT 1", 2.5)
        described_class.record_sql("SELECT 2", 1.5)
        [200, { Rack::CONTENT_TYPE => "text/html" }, [+"<body>ok</body>"]]
      end
    end
  end
  let(:middleware) { described_class.new(inner_app) }
  let(:request) { Rack::MockRequest.new(middleware) }
  let(:storage) { middleware.config.storage_instance }

  it "defaults to nil, validates callability, and skips summary work when unconfigured" do
    expect(config.on_profile_complete).to be_nil
    expect { config.on_profile_complete = "invalid" }.to raise_error(ArgumentError)
    expect { config.merge!(on_profile_complete: 123) }.to raise_error(ArgumentError)
    expect(described_class::ProfileSummary).not_to receive(:from_page)
    expect(request.get("/books").status).to eq(200)
  end

  it "reports immutable summaries for HTML, JSON/non-2xx, and live reports without leaking callback SQL" do
    config.on_profile_complete =
      lambda do |summary|
        described_class.record_sql("SELECT 1 FROM callback", 50)
        summaries << summary
      end

    html = request.get("/books?token=secret")
    json = request.post("/api/items?secret=1")
    agent = request.get("/books?pp=agent&token=secret")
    results = request.get("/books?pp=results&token=secret")

    expect([html.status, json.status, agent.status, results.status]).to eq([200, 422, 200, 200])
    expect(html.body).to include('id="mini-profiler"')
    expect(summaries.size).to eq(4)

    first = summaries[0]
    expect(first).to be_a(described_class::ProfileSummary).and be_frozen
    expect([first.id, first.name, first.request_method]).to all(be_frozen)
    expect(first.to_h).to include(
      id: html["X-MiniProfiler-Ids"],
      name: "/books",
      request_method: "GET",
      status: 200,
      sql_count: 2,
      sql_duration_ms: 4.0,
    )
    expect(first.duration_ms).to be_a(Numeric).and be >= 0
    expect(storage.load(first.id)[:sql_count]).to eq(2)
    expect(summaries[1].to_h).to include(name: "/api/items", request_method: "POST", status: 422)
    expect(summaries[2].to_h).to include(
      id: agent["x-miniprofiler-agent-id"],
      name: "/books",
      status: 200,
      sql_count: 2,
    )
    expect(summaries[3].to_h).to include(name: "/books", status: 200, sql_count: 2)
    expect(storage.load(summaries[3].id)).not_to be_nil
  end

  it "requires both a valid cookie and authorization, including for direct HTML reports" do
    config.authorization_mode = :allow_authorized
    config.on_profile_complete = ->(summary) { summaries << summary }
    first = request.get("/admin?pp=results")
    auth = { "HTTP_COOKIE" => Array(first["set-cookie"]).first.split(";").first }
    denied = request.get("/books?pp=results", auth)
    [first, denied].each do |response|
      expect(response["x-miniprofiler-results-path"]).to be_nil
      expect(response["x-miniprofiler-report"]).to be_nil
    end
    expect(summaries).to be_empty
    allowed = request.get("/admin?pp=results", auth)
    expect(allowed["x-miniprofiler-report"]).to eq("1")
    expect(summaries.map(&:name)).to eq(["/admin"])
  end

  it "ignores internal routes, skipped and discarded requests, tools and sampled snapshots" do
    config.on_profile_complete = ->(summary) { summaries << summary }
    config.skip_paths = ["/health"]
    %w[
      /mini-profiler-resources/settings
      /mini-profiler-resources/results?id=missing
      /mini-profiler-resources/snapshots
      /rack-mini-profiler/requests
      /books?pp=skip
      /health
      /discard?pp=results
      /books?pp=help
    ].each { |path| request.get(path) }

    config.enabled = false
    request.get("/books")
    config.enabled = true
    config.authorization_mode = :allow_authorized
    config.snapshot_every_n_requests = 1
    request.get("/books")
    expect(storage.snapshots_overview).not_to be_empty
    expect(summaries).to be_empty
  end

  it "rescues StandardError from the callback without breaking the response" do
    logger = instance_double(Logger, warn: nil)
    config.logger = logger
    config.on_profile_complete = ->(_summary) { raise "callback boom" }
    response = request.get("/books")
    expect(response.status).to eq(200)
    expect(response.body).to include("<body>ok", 'id="mini-profiler"')
    expect(response["X-MiniProfiler-Ids"]).not_to be_nil
    expect(logger).to have_received(:warn).with(/RuntimeError/)
  end
end
