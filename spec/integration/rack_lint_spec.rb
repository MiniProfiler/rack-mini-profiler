# frozen_string_literal: true

require "rack/lint"
require "rack/mock"

describe Rack::MiniProfiler, "#call" do
  before { described_class.reset_config }

  let(:request) do
    app =
      lambda do |_env|
        html = +"<html><body>Hi</body></html>"
        [
          200,
          { Rack::CONTENT_TYPE => "text/html", Rack::CONTENT_LENGTH => html.bytesize.to_s },
          [html],
        ]
      end
    # Lint the profiler's final response, not just the application it wraps.
    Rack::MockRequest.new(Rack::Lint.new(described_class.new(app)))
  end

  it "serves Rack-compliant profiler pages, settings and missing results" do
    expect(request.get("/mini-profiler-resources/snapshots").status).to eq(200)
    expect(request.get("/mini-profiler-resources/settings").status).to eq(200)
    expect(request.get("/mini-profiler-resources/results?id=missing").status).to eq(404)
  end

  it "injects the profiler into HTML and serves the recorded profile as JSON" do
    page = request.get("/html")
    expect(page.status).to eq(200)
    expect(page.body).to include("/mini-profiler-resources/includes.js")

    id = page["X-MiniProfiler-Ids"].split(",").first
    results =
      request.post(
        "/mini-profiler-resources/results",
        :params => {
          id: id,
        },
        "HTTP_X_REQUESTED_WITH" => "XMLHttpRequest",
      )
    expect(results.status).to eq(200)
    expect(results.media_type).to eq("application/json")
    expect(JSON.parse(results.body)["id"]).to eq(id)
  end
end
