# frozen_string_literal: true

require "rack/test"

describe "Rack::MiniProfiler - trace_exceptions" do
  include Rack::Test::Methods

  before { Rack::MiniProfiler.reset_config }
  after { Rack::MiniProfiler.reset_config }

  # Backtrace location of the `raise` for the given exception class in the app below
  def raise_location(klass)
    line = File.readlines(__FILE__).index { |l| l.match?(/^\s*raise .*Test #{klass} Exception/) }
    "  #{__FILE__}:#{line + 1}:"
  end

  def app
    @app ||=
      Rack::Builder
        .new do
          use Rack::MiniProfiler
          map "/no_exceptions" do
            run lambda { |_env| [200, { Rack::CONTENT_TYPE => "text/html" }, "<h1>Success</h1>"] }
          end
          map "/raise_exceptions" do
            # This route raises 3 exceptions, catches them, and returns a successful response
            run lambda { |_env|
                  begin
                    raise "Test RuntimeError Exception"
                  rescue StandardError
                    # Ignore the exception
                  end
                  begin
                    raise NameError, "Test NameError Exception"
                  rescue StandardError
                    # Ignore the exception
                  end
                  begin
                    raise NoMethodError, "Test NoMethodError Exception"
                  rescue StandardError
                    # Ignore the exception
                  end
                  [
                    200,
                    { Rack::CONTENT_TYPE => "text/html" },
                    "<h1>Exception raised but success returned</h1>",
                  ]
                }
          end
        end
        .to_app
  end

  it "with no exceptions" do
    get "/no_exceptions", pp: "trace-exceptions"
    expect(last_response.body).to include("No exceptions")
  end

  it "returns a 400 for invalid filters and malformed Rack queries" do
    [
      "trace_exceptions_filter=%5B",
      "trace_exceptions_filter=%FF",
      "trace_exceptions_filter[]=RuntimeError",
      "trace_exceptions_filter=#{Rack::Utils.escape("é" * 513)}",
      "trace_exceptions_filter=%XX",
      "trace_exceptions_filter[klass]=NameError&trace_exceptions_filter[]=RuntimeError",
    ].each do |option|
      env =
        Rack::MockRequest.env_for("/raise_exceptions").merge(
          "QUERY_STRING" => "pp=trace-exceptions&#{option}",
        )
      status, headers, body = app.call(env)
      expect(status).to eq(400)
      expect(headers[Rack::CACHE_CONTROL]).to eq("no-store")
      expect(body).to eq(["Invalid trace-exceptions options."])
    end
  end

  it "uses a per-regexp timeout and returns a 400 when matching times out" do
    regexp = instance_double(Regexp)
    allow(Regexp).to receive(:new).and_call_original
    expect(Regexp).to receive(:new).with("RuntimeError", timeout: 0.05).and_return(regexp)
    expect(regexp).to receive(:match?).with("RuntimeError").and_raise(Regexp::TimeoutError)

    get "/raise_exceptions", pp: "trace-exceptions", trace_exceptions_filter: "RuntimeError"
    expect(last_response.status).to eq(400)
    expect(last_response.body).to eq("Invalid trace-exceptions options.")
  end

  it "leaves an unauthorized app response untouched without parsing trace options" do
    Rack::MiniProfiler.config.authorization_mode = :allow_authorized
    profiler =
      Rack::MiniProfiler.new(
        lambda do |env|
          Rack::MiniProfiler.authorize_request if env["authorize"]
          [200, {}, ["unchanged"]]
        end,
      )
    request = Rack::MockRequest.new(profiler)
    first = request.get("/", "authorize" => true)
    cookie = Array(first[Rack::SET_COOKIE]).first.split(";").first
    query = "pp=trace-exceptions&trace_exceptions_filter=%5B"
    expect(Rack::Utils).not_to receive(:parse_nested_query).with(query)

    response = request.get("/?#{query}", "HTTP_COOKIE" => cookie)
    expect(response.status).to eq(200)
    expect(response.body).to eq("unchanged")
    expect(response["x-miniprofiler-report"]).to be_nil
  end

  it "propagates app exceptions instead of reporting a filter error" do
    app = ->(_env) { raise RegexpError, "app error" }
    profiler = Rack::MiniProfiler.new(app)
    request = Rack::MockRequest.new(profiler)

    expect { request.get("/?pp=trace-exceptions&trace_exceptions_filter=%5B") }.to raise_error(
      RegexpError,
      "app error",
    )
  end

  describe "with exceptions" do
    it "unfiltered" do
      get "/raise_exceptions", pp: "trace-exceptions"
      expect(last_response.body).to include("Exceptions: (3 total)")
      expect(last_response.body).to include('RuntimeError - "Test RuntimeError Exception"')
      expect(last_response.body).to include('NameError - "Test NameError Exception"')
      expect(last_response.body).to include('NoMethodError - "Test NoMethodError Exception"')
      expect(last_response.body).to include("  #{__FILE__}")
    end

    it "with a single filtered exception" do
      get "/raise_exceptions",
          :pp => "trace-exceptions",
          "trace_exceptions_filter" => "RuntimeError"
      expect(last_response.body).to include("Exceptions: (2 total)")
      expect(last_response.body).not_to include('RuntimeError - "Test RuntimeError Exception"')
      expect(last_response.body).to include('NameError - "Test NameError Exception"')
      expect(last_response.body).to include('NoMethodError - "Test NoMethodError Exception"')
      expect(last_response.body).not_to include(raise_location("RuntimeError"))
      expect(last_response.body).to include(raise_location("NameError"))
      expect(last_response.body).to include(raise_location("NoMethodError"))
    end

    it "with a multiple filtered exceptions" do
      get "/raise_exceptions",
          :pp => "trace-exceptions",
          "trace_exceptions_filter" => "NameError|NoMethodError"
      expect(last_response.body).to include("Exceptions: (1 total)")
      expect(last_response.body).to include('RuntimeError - "Test RuntimeError Exception"')
      expect(last_response.body).not_to include('NameError - "Test NameError Exception"')
      expect(last_response.body).not_to include('NoMethodError - "Test NoMethodError Exception"')
      expect(last_response.body).to include(raise_location("RuntimeError"))
      expect(last_response.body).not_to include(raise_location("NameError"))
      expect(last_response.body).not_to include(raise_location("NoMethodError"))
    end
  end
end
