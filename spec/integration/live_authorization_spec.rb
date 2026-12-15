# frozen_string_literal: true

require "rack/mock"

describe Rack::MiniProfiler, "#call" do
  before do
    described_class.reset_config
    described_class.config.authorization_mode = :allow_authorized
  end

  after { described_class.reset_config }

  # ActionController::Live copies the parent thread's locals into a worker.
  def live_thread(&action)
    parent = Thread.current
    locals = parent.keys.to_h { |key| [key, parent[key]] }
    Thread.new do
      locals.each { |key, value| Thread.current[key] = value }
      action.call
    end
  end

  def request(cookie = nil)
    app =
      described_class.new(
        lambda do |_env|
          yield
          [200, { Rack::CONTENT_TYPE => "application/json" }, ["{}"]]
        end,
      )
    Rack::MockRequest.new(app).get("/live", "HTTP_COOKIE" => cookie)
  end

  it "issues the first cookie and requires authorization again on every request" do
    authorize = -> { live_thread { described_class.authorize_request }.value }
    first = request(&authorize)
    cookie = first["Set-Cookie"].split(";").first
    expect(cookie).to start_with("__profilin=")
    expect(first["X-MiniProfiler-Ids"]).to be_nil
    expect(request(cookie, &authorize)["X-MiniProfiler-Ids"]).not_to be_nil
    expect(request(cookie) { live_thread {}.value }["X-MiniProfiler-Ids"]).to be_nil
  end

  it "honors revocation in the controller thread" do
    response =
      request do
        described_class.authorize_request
        live_thread { described_class.deauthorize_request }.value
      end
    expect(response["Set-Cookie"]).to be_nil
  end

  it "does not let a previous stream authorize a later request on the same thread" do
    resume = Queue.new
    stream = nil
    request do
      stream =
        live_thread do
          resume.pop
          described_class.authorize_request
        end
    end
    response =
      request do
        resume << true
        stream.value
      end
    expect(response["Set-Cookie"]).to be_nil
  ensure
    resume << true
    stream&.join
  end

  it "isolates a nested request and restores the outer decision even on errors" do
    response =
      request do
        live_thread { described_class.authorize_request }.value
        expect(request {}["Set-Cookie"]).to be_nil
        expect { request { raise "boom" } }.to raise_error("boom")
      end
    expect(response["Set-Cookie"]).to include("__profilin=")
  end
end
