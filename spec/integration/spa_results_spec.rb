# frozen_string_literal: true

require "rack/mock"

describe Rack::MiniProfiler, "#live_report" do
  before { described_class.reset_config }
  after { described_class.reset_config }

  let(:config) { described_class.config }
  let(:calls) { [] }
  let(:application) do
    lambda do |env|
      calls << env
      described_class.record_sql("SELECT 7", 3)
      status = { "/redirect" => 302, "/error" => 422, "/create" => 201 }.fetch(
        env["PATH_INFO"],
        200,
      )
      [status, { Rack::CONTENT_TYPE => "application/json" }, ['{"items":[7]}']]
    end
  end
  let(:app) { described_class.new(application) }
  let(:storage) { app.config.storage_instance }
  let(:request) { Rack::MockRequest.new(app) }
  let(:header) { { "HTTP_X_RACK_MINI_PROFILER" => "results" } }

  def embedded_data(response)
    JSON.parse(
      response.body[%r{<script id="profiler-data" type="application/json">(.*?)</script>}m, 1],
    )
  end

  it "links to the exact stored profile without replaying a request, even with the badge disabled" do
    config.auto_inject = false
    config.base_url_path = "/custom"
    mounted = Rack::MockRequest.new(Rack::URLMap.new("/mount" => app))
    responses = [
      mounted.get("/mount/api"),
      mounted.post("/mount/create"),
      mounted.get("/mount/redirect"),
      mounted.get("/mount/error"),
    ]
    expect(responses.map(&:status)).to eq([200, 201, 302, 422])
    responses.each do |response|
      expect(response.body).to eq('{"items":[7]}')
      path = response["x-miniprofiler-results-path"]
      expect(path).to match(%r{\A/mount/custom/results\?id=[a-z0-9]+\z})
      page = embedded_data(mounted.get(path))
      expect(page["id"]).to eq(path.split("=").last)
      expect(page["response_status"]).to eq(response.status)
    end
    expect(calls.size).to eq(4)
  end

  it "returns a standalone HTML profile for either selector without touching the badge queue" do
    config.auto_inject = false
    expect(storage).not_to receive(:set_unviewed)
    expect(storage).not_to receive(:get_unviewed_ids)
    get = request.get("/api?pp=results")
    post = request.post("/create?x=1", header.merge(input: "pp=skip"))
    [get, post].each do |response|
      expect(response.status).to eq(200)
      expect(response.media_type).to eq("text/html")
      expect(response[Rack::CACHE_CONTROL]).to eq("no-store")
      expect(response["x-miniprofiler-report"]).to eq("1")
      expect(response["x-miniprofiler-ids"]).to be_nil
      expect(response.body).to include("profiler-result-full", "SELECT 7", "includes.js")
      expect(response.body).not_to include('{"items":[7]}')
      expect(response["x-miniprofiler-results-path"]).to eq(
        "/mini-profiler-resources/results?id=#{embedded_data(response)["id"]}",
      )
    end
    expect(embedded_data(post)["response_status"]).to eq(201)
    expect(calls.size).to eq(2)
    expect(calls.last["rack.input"].read).to eq("pp=skip")
  end

  it "decodes the configured selector but rejects lookalikes, conflicts and HEAD" do
    config.profile_parameter = "profile"
    expect(request.get("/api?%70rofile=%72esults").media_type).to eq("text/html")
    %w[
      pp=results
      xprofile=results
      profile=results2
      profile=results&profile=results
      profile=agent&profile=results
    ].each { |query| expect(request.get("/api?#{query}").media_type).to eq("application/json") }
    expect(request.get("/api?profile=agent", header).media_type).to eq("application/json")
    expect(request.head("/api", header)["x-miniprofiler-report"]).to be_nil
  end

  it "omits unsafe paths and can render the report in memory after a storage failure" do
    ["//other.host", '/\\evil', "/mounted?x", "/" + "x" * 2048].each do |mount|
      expect(request.get("/api", "SCRIPT_NAME" => mount)["x-miniprofiler-results-path"]).to be_nil
    end
    allow(storage).to receive(:save).and_raise("storage secret")
    expect(config.storage_failure).to receive(:call).twice
    expect(request.get("/api")["x-miniprofiler-results-path"]).to be_nil
    response = request.get("/api", header)
    expect(response["x-miniprofiler-results-path"]).to be_nil
    expect(response.body).to include("profiler-result-full")
    expect(response.body).not_to include("storage secret")
  end

  it "closes the replaced body without enumerating it and does not forward app headers" do
    body = instance_double(IO)
    expect(body).not_to receive(:each)
    expect(body).to receive(:close).once
    allow(application).to receive(:call).and_return(
      [302, { "location" => "/next", "set-cookie" => "app=private" }, body],
    )
    response = request.get("/redirect", header)
    expect(embedded_data(response)["response_status"]).to eq(302)
    expect(response["location"]).to be_nil
    expect(response["set-cookie"].to_s).not_to include("app=private")
  end
end
