# frozen_string_literal: true

require "rack"

describe Rack::MiniProfiler::ClientSettings do
  describe "with settings" do
    before do
      @store = Rack::MiniProfiler::MemoryStore.new
      settings = URI.encode_www_form_component("dp=t,bt=1")
      @settings =
        Rack::MiniProfiler::ClientSettings.new(
          { "HTTP_COOKIE" => "__profilin=#{settings};" },
          @store,
          Process.clock_gettime(Process::CLOCK_MONOTONIC),
        )
    end

    it "has the cookies" do
      expect(@settings.has_valid_cookie?).to be(true)
    end

    it "has profiling disabled" do
      expect(@settings.disable_profiling?).to be(true)
    end

    it "has backtrace set to full" do
      expect(@settings.backtrace_full?).to be(true)
    end

    it "does not write cookie changes if no change" do
      hash = {}
      @settings.write!(hash)
      expect(hash).to eq({})
    end

    it "correctlies write cookie changes if changed" do
      @settings.disable_profiling = false
      hash = {}
      @settings.write!(hash)
      expect(hash).not_to eq({})
    end

    it "sets cookie path to / by default" do
      @settings.disable_profiling = false
      hash = {}
      @settings.write!(hash)
      expect(hash[Rack::SET_COOKIE]).to include("path=/;")
    end

    it "correctlies set cookie with correct path" do
      Rack::MiniProfiler.config.cookie_path = "/test"
      @settings.disable_profiling = false
      hash = {}
      @settings.write!(hash)
      expect(hash[Rack::SET_COOKIE]).to include("path=/test;")
    end

    it "writes auth token for authorized reqs" do
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized
      Rack::MiniProfiler.authorize_request
      hash = {}
      @settings.write!(hash)
      expect(hash[Rack::SET_COOKIE]).to include(@store.allowed_tokens.join("|"))
    end

    it "keeps an explicit backtrace choice even when it matches the tokenless cookie" do
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized
      Rack::MiniProfiler.authorize_request
      @settings.backtrace_level = described_class::BACKTRACE_FULL

      hash = {}
      @settings.write!(hash)

      expect(Array(hash[Rack::SET_COOKIE]).first).to include("bt%3D1")
    ensure
      Rack::MiniProfiler.deauthorize_request
    end

    it "does nothing on short unauthed requests" do
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized
      Rack::MiniProfiler.deauthorize_request
      hash = {}
      @settings.handle_cookie([200, hash, []])

      expect(hash).to eq({})
    end

    it "discards on long unauthed requests" do
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized
      Rack::MiniProfiler.deauthorize_request
      hash = {}
      clock_travel(Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1) do
        @settings.handle_cookie([200, hash, []])
      end

      expect(hash[Rack::SET_COOKIE]).to include("max-age=0")
    end
  end

  describe "viewer cookie preferences" do
    let(:profiler) { Rack::MiniProfiler }
    let(:store) { Rack::MiniProfiler::MemoryStore.new }
    let(:viewer_path) { "/rack-mini-profiler/requests" }
    let(:settings_path) { "/mini-profiler-resources/settings" }
    let(:request) do
      app =
        lambda do |env|
          if env["PATH_INFO"] == "/authorized"
            profiler.authorize_request
            [200, {}, []]
          else
            [404, {}, []]
          end
        end
      Rack::MockRequest.new(
        profiler.new(app, authorization_mode: :allow_authorized, storage_instance: store),
      )
    end

    before { profiler.reset_config }
    after { profiler.reset_config }

    def cookie_header(settings)
      { "HTTP_COOKIE" => "__profilin=#{Rack::Utils.escape(settings)}" }
    end

    def written_cookie(response)
      Rack::Utils.unescape(Array(response[Rack::SET_COOKIE]).first.split(";").first)
    end

    { "no token" => "", "an expired token" => ",a=expired" }.each do |description, auth|
      it "drops inherited full backtraces but keeps profiling disabled with #{description}" do
        allow(store).to receive(:allowed_tokens).and_return(%w[current previous])

        response = request.get("/authorized", cookie_header("p=t,dp=t,bt=1#{auth}"))

        expect(written_cookie(response)).to eq("__profilin=p=t,dp=t,a=current|previous")
      end

      it "drops inherited full backtraces on an early-authorized viewer request with #{description}" do
        allow(store).to receive(:allowed_tokens).and_return(%w[current previous])
        profiler.config.pre_authorize_cb =
          lambda do |env|
            profiler.authorize_request if env["PATH_INFO"] == viewer_path
            true
          end

        response = request.get(viewer_path, cookie_header("p=t,bt=1#{auth}"))

        expect(response.status).to eq(200)
        expect(written_cookie(response)).to eq("__profilin=p=t,a=current|previous")
      end
    end

    it "keeps both profiling and SQL backtrace opt-outs after token expiry" do
      allow(store).to receive(:allowed_tokens).and_return(%w[current previous])

      response = request.get("/authorized", cookie_header("p=t,dp=t,bt=2,a=expired"))

      expect(written_cookie(response)).to eq("__profilin=p=t,dp=t,bt=2,a=current|previous")
    end

    it "drops inherited normal backtraces if the default is none" do
      profiler.config.default_backtrace_level = :none
      allow(store).to receive(:allowed_tokens).and_return(%w[current previous])

      response = request.get("/authorized", cookie_header("p=t,bt=3,a=expired"))

      expect(written_cookie(response)).to eq("__profilin=p=t,a=current|previous")
    end

    it "keeps inherited normal backtraces if the default is full" do
      profiler.config.default_backtrace_level = :full
      allow(store).to receive(:allowed_tokens).and_return(%w[current previous])

      response = request.get("/authorized", cookie_header("p=t,bt=3,a=expired"))

      expect(written_cookie(response)).to eq("__profilin=p=t,bt=3,a=current|previous")
    end

    it "keeps preferences when application authorization renews an overlapping token" do
      expect(store).to receive(:allowed_tokens).once.and_return(%w[current previous])

      response = request.get("/authorized", cookie_header("p=t,dp=t,bt=1,a=previous"))

      expect(written_cookie(response)).to eq("__profilin=p=t,dp=t,bt=1,a=current|previous")
    end

    it "writes a changed setting but keeps the overlapping cookie token on the settings endpoint" do
      expect(store).to receive(:allowed_tokens).once.and_return(%w[current previous])

      response =
        request.post(
          settings_path,
          cookie_header("p=t,dp=t,bt=1,a=previous").merge(
            "HTTP_X_REQUESTED_WITH" => "XMLHttpRequest",
            "CONTENT_TYPE" => "application/x-www-form-urlencoded",
            :input => "backtrace=none",
          ),
        )

      expect(response.status).to eq(200)
      expect(written_cookie(response)).to eq("__profilin=p=t,dp=t,bt=2,a=previous")
    end

    it "does not look up tokens on skipped asset requests" do
      profiler.config.skip_paths = ["/assets/"]
      expect(store).not_to receive(:allowed_tokens)

      response = request.get("/assets/app.js", cookie_header("p=t,dp=t,bt=1,a=previous"))

      expect(response[Rack::SET_COOKIE]).to be_nil
    end
  end

  describe "default_backtrace_level" do
    after { Rack::MiniProfiler.reset_config }

    def build_settings(cookie = nil)
      env =
        cookie ? { "HTTP_COOKIE" => "__profilin=#{URI.encode_www_form_component(cookie)};" } : {}
      Rack::MiniProfiler::ClientSettings.new(
        env,
        Rack::MiniProfiler::MemoryStore.new,
        Process.clock_gettime(Process::CLOCK_MONOTONIC),
      )
    end

    it "uses normal backtraces by default" do
      settings = build_settings
      expect(settings.backtrace_normal?).to be(true)
      expect(settings.backtrace_none?).to be(false)
    end

    it "uses the configured level when there is no override" do
      Rack::MiniProfiler.config.default_backtrace_level = :none
      expect(build_settings.backtrace_none?).to be(true)
    end

    it "lets the cookie override the configured level" do
      Rack::MiniProfiler.config.default_backtrace_level = :none
      expect(build_settings("p=t,bt=3").backtrace_normal?).to be(true)
    end

    it "does not store an override matching the configured level" do
      Rack::MiniProfiler.config.default_backtrace_level = :none
      settings = build_settings("p=t,bt=3")
      settings.backtrace_level = Rack::MiniProfiler::ClientSettings::BACKTRACE_NONE
      expect(settings.backtrace_level).to be_nil

      hash = {}
      settings.write!(hash)
      expect(hash[Rack::SET_COOKIE]).not_to include("bt")
    end
  end

  it "does not have settings by default" do
    expect(
      Rack::MiniProfiler::ClientSettings.new(
        {},
        Rack::MiniProfiler::MemoryStore.new,
        Process.clock_gettime(Process::CLOCK_MONOTONIC),
      ).has_valid_cookie?,
    ).to eq(false)
  end

  describe "lazy request parsing and unprofiled fast path" do
    after do
      Rack::MiniProfiler.deauthorize_request
      Rack::MiniProfiler.reset_config
    end

    it "skips Rack::Request allocation when HTTP_COOKIE does not contain __profilin" do
      store = Rack::MiniProfiler::MemoryStore.new
      expect(Rack::Request).not_to receive(:new)

      no_cookie = described_class.new({}, store, Process.clock_gettime(Process::CLOCK_MONOTONIC))
      other_cookie =
        described_class.new(
          { "HTTP_COOKIE" => "session=abc; theme=dark" },
          store,
          Process.clock_gettime(Process::CLOCK_MONOTONIC),
        )

      expect(no_cookie.has_valid_cookie?).to be(false)
      expect(other_cookie.has_valid_cookie?).to be(false)
    end

    it "lazily builds Rack::Request in write! to set the secure flag on HTTPS requests" do
      store = Rack::MiniProfiler::MemoryStore.new
      settings =
        described_class.new(
          { "rack.url_scheme" => "https" },
          store,
          Process.clock_gettime(Process::CLOCK_MONOTONIC),
        )
      headers = {}
      settings.write!(headers)

      expect(headers[Rack::SET_COOKIE]).to include("secure")
    end

    it "skips Process.clock_gettime in handle_cookie when unauthorized without a profiler cookie" do
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized
      Rack::MiniProfiler.deauthorize_request
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC) - 10
      settings = described_class.new({}, Rack::MiniProfiler::MemoryStore.new, start)

      expect(Process).not_to receive(:clock_gettime)
      headers = {}
      settings.handle_cookie([200, headers, []])
      expect(headers).to eq({})
    end
  end
end
