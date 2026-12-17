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

  it "captures only exceptions raised on the current request thread and fiber" do
    started = Queue.new
    raised = Queue.new
    worker = nil
    app =
      lambda do |_env|
        worker =
          Thread.new do
            started.pop
            begin
              raise "OTHER-THREAD-SECRET token=abc123"
            rescue StandardError
              # Handled on background thread
            ensure
              raised << true
            end
          end
        started << true
        raised.pop

        Fiber
          .new do
            raise "OTHER-FIBER-SECRET token=xyz789"
          rescue StandardError
            # Handled on another fiber in the same thread
          end
          .resume

        begin
          raise "CURRENT-THREAD-EXCEPTION"
        rescue StandardError
          # Handled on request thread
        end
        [200, { Rack::CONTENT_TYPE => "text/plain" }, ["ok"]]
      end

    profiler = Rack::MiniProfiler.new(app)
    response = Rack::MockRequest.new(profiler).get("/?pp=trace-exceptions")
    worker&.join

    expect(response.status).to eq(200)
    expect(response.body).to include("Exceptions: (1 total)")
    expect(response.body).to include('RuntimeError - "CURRENT-THREAD-EXCEPTION"')
    expect(response.body).not_to include("OTHER-THREAD-SECRET")
    expect(response.body).not_to include("OTHER-FIBER-SECRET")
  end

  it "caps traced exceptions and handles empty messages, nil backtraces, and invalid encodings" do
    app =
      lambda do |_env|
        1005.times do |i|
          raise "Loop error #{i}"
        rescue StandardError
          # Ignore
        end
        [200, { Rack::CONTENT_TYPE => "text/plain" }, ["ok"]]
      end

    profiler = Rack::MiniProfiler.new(app)
    response = Rack::MockRequest.new(profiler).get("/?pp=trace-exceptions")
    expect(response.status).to eq(200)
    expect(response.body).to include("Exceptions: (1000 total)")
    expect(response.body).to include("(5 additional exceptions omitted; capture limit reached)")

    bad_message_class =
      Class.new(StandardError) do
        def message
          raise "broken message"
        end
      end
    anon_exception = Class.new(StandardError).new("anonymous")
    empty_exception = RuntimeError.new("")
    binary_exception = RuntimeError.new("bad\xFF".b)
    utf7_exception = RuntimeError.new("utf7-msg".dup.force_encoding(Encoding::UTF_7))
    _status, _headers, body =
      profiler.dump_exceptions(
        [empty_exception, binary_exception, utf7_exception, anon_exception, bad_message_class.new],
      )
    text = body.join
    expect(text).to include('RuntimeError - ""')
    expect(text).to include("RuntimeError - \"bad\uFFFD\"")
    expect(text).to include('RuntimeError - "utf7-msg"')
    expect(text).to include("anonymous")
    expect(text).to include("[unformattable exception: RuntimeError]")
    expect(text.valid_encoding?).to be(true)
  end

  it "returns a 400 when Rack raises RangeError on oversized query strings" do
    allow(Rack::Utils).to receive(:parse_nested_query).and_raise(RangeError, "query limit exceeded")

    get "/raise_exceptions", pp: "trace-exceptions"
    expect(last_response.status).to eq(400)
    expect(last_response.body).to eq("Invalid trace-exceptions options.")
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
