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

    it "extracts __profilin without allocating Rack::Request on typical multi-cookie headers" do
      store = Rack::MiniProfiler::MemoryStore.new
      cookies = (1..19).map { |i| "cookie_#{i}=val_#{i}_%20abc" }
      cookies.insert(10, "__profilin=#{URI.encode_www_form_component("p=t,dp=t,bt=1,a=tok1|tok2")}")
      header = cookies.join("; ")

      expect(Rack::Request).not_to receive(:new)
      settings =
        described_class.new(
          { "HTTP_COOKIE" => header },
          store,
          Process.clock_gettime(Process::CLOCK_MONOTONIC),
        )

      expect(settings.has_valid_cookie?).to be(true)
      expect(settings.disable_profiling?).to be(true)
      expect(settings.backtrace_full?).to be(true)
      expect(settings.instance_variable_get(:@orig_auth_tokens)).to eq(%w[tok1 tok2])
    end

    it "reuses an already-populated rack.request.cookie_hash when cookie_string matches" do
      store = Rack::MiniProfiler::MemoryStore.new
      header = "__profilin=p%3Dt%2Cdp%3Dt"
      env = {
        "HTTP_COOKIE" => header,
        "rack.request.cookie_string" => header,
        "rack.request.cookie_hash" => {
          "__profilin" => "p=t,bt=1",
        },
      }

      expect(Rack::Request).not_to receive(:new)
      settings = described_class.new(env, store, Process.clock_gettime(Process::CLOCK_MONOTONIC))
      expect(settings.backtrace_full?).to be(true)
      expect(settings.disable_profiling?).to be(false)
    end

    it "matches Rack::Request#cookies exactly across edge cases and fuzzed headers" do
      store = Rack::MiniProfiler::MemoryStore.new
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      edge_cases = [
        "",
        "__profilin",
        "__profilin=",
        "__profilin=p%3Dt%2Cbt%3D1",
        " __profilin=p=t",
        ";__profilin=p=t",
        "; __profilin=p=t",
        ";   __profilin=p=t",
        ";\t__profilin=p=t",
        ";\n__profilin=p=t",
        "a=1; __profilin=p=t; b=2",
        "a=1;__profilin=p=t ; b=2",
        "a=1; __profilin=p=t+x%20y",
        "a=1; __profilin=%ZZ%2",
        "a=1; __profilin=%FF",
        "a=1; __profilin=p=t=u",
        "x__profilin=bad; __profilin=good",
        "__profilin_x=bad; __profilin=good",
        "__profilin =bad; __profilin=good",
        "foo=__profilin=bad; __profilin=good",
        "foo=bar __profilin=bad; __profilin=good",
        "__profilin; __profilin=later",
        "__profilin=first; __profilin=second",
        "__profilin=; __profilin=second",
        "a=1,__profilin=comma",
        "a=1; b=2,3; __profilin=p%3Dt%2Ca%3Dtok1%7Ctok2",
        "a=1; ; ; __profilin=ok",
        ";;;__profilin=ok;;;",
        '__profilin="quoted"',
        "a=café; __profilin=p%3Dt",
        "a=1; __profilin=café".b,
        "a=1; __profilin=p%3Dt".b,
        "a=1; __profilin=p%3Dt".encode(Encoding::US_ASCII),
        "a=1; __profilin=p=t".b,
        "a=1; __profilin=p=t".encode(Encoding::US_ASCII),
        "__profilin=p%3Dt%2Cbt%3D1%2Cx%3D%FF".b,
        "__profilin=p%3Dt%2Cbt%3D1%2Cx%3D%FF".encode(Encoding::US_ASCII),
        "__profilin=p%3Dt%2Cdp%3Dt%2Cbt%3D1%2Ca%3Dtok1%7Ctok2%2Cx%3D%FF".b,
        "__profilin=p%3Dt%2Cdp%3Dt%2Cbt%3D1%2Ca%3Dtok1%7Ctok2%2Cx%3D%FF".encode(Encoding::US_ASCII),
        "a=1; __profilin=p%3Dt%2Cbt%3D1%2Ca%3Dtok1%7Ctok2%2C%FE".b,
        "a=1; __profilin=p%3Dt%2Cbt%3D1%2Ca%3Dtok1%7Ctok2%2C%FE".encode(Encoding::US_ASCII),
        "a=1; __profilin=p=t,dp=t,bt=1,a=tok1|tok2,\xFF".b,
        "a=1; __profilin=p%3Dt%2Cbt%3D1%2C%ZZ".b,
        "a=1; __profilin=p%3Dt%2Cbt%3D1%2C%ZZ".encode(Encoding::US_ASCII),
      ]

      rng = Random.new(12_345)
      tokens = [
        "__profilin",
        "x__profilin",
        "__profilin2",
        "a",
        "b",
        "session",
        "p=t",
        "p%3Dt%2Ca%3D1%7C2",
        "1+2",
        "%ZZ",
        "%FF",
        "%20",
        "",
        " ",
        "  ",
        ";",
        ",",
        "=",
        "\t",
        '"q"',
      ]
      fuzzed = Array.new(500) { Array.new(rng.rand(1..12)) { tokens[rng.rand(tokens.size)] }.join }
      fuzzed += fuzzed.first(100).map(&:b)
      fuzzed += fuzzed.first(100).map { |s| s.encode(Encoding::US_ASCII) }

      (edge_cases + fuzzed).each do |header|
        expected = Rack::Request.new({ "HTTP_COOKIE" => header }).cookies["__profilin"]
        settings = described_class.new({ "HTTP_COOKIE" => header }, store, now)
        actual = settings.instance_variable_get(:@cookie)

        expect(actual).to eq(expected),
        "mismatch for #{header.inspect} (#{header.encoding}): expected #{expected.inspect}, got #{actual.inspect}"
        if expected && actual
          expect(actual.encoding).to eq(expected.encoding),
          "encoding mismatch for #{header.inspect} (#{header.encoding}): expected #{expected.encoding}, got #{actual.encoding}"
          expect(actual.valid_encoding?).to eq(expected.valid_encoding?),
          "valid_encoding? mismatch for #{header.inspect} (#{header.encoding}): expected #{expected.valid_encoding?}, got #{actual.valid_encoding?}"
        end
      end
    end

    it "rejects preferences and auth tokens when percent-encoded invalid UTF-8 appears in binary or US-ASCII headers" do
      store = Rack::MiniProfiler::MemoryStore.new
      token = store.allowed_tokens.first
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized

      raw_header = "__profilin=p%3Dt%2Cdp%3Dt%2Cbt%3D1%2Ca%3D#{token}%2Cx%3D%FF"
      [raw_header.b, raw_header.encode(Encoding::US_ASCII), raw_header].each do |header|
        rack_val = Rack::Request.new({ "HTTP_COOKIE" => header }).cookies["__profilin"]
        expect(rack_val.encoding).to eq(Encoding::UTF_8)
        expect(rack_val.valid_encoding?).to be(false)

        settings = described_class.new({ "HTTP_COOKIE" => header }, store, now)
        expect(settings.disable_profiling?).to be(false)
        expect(settings.backtrace_full?).to be(false)
        expect(settings.has_valid_cookie?).to be(false)
      end
    ensure
      Rack::MiniProfiler.reset_config
    end

    it "matches Rack::Request#cookies when invalid UTF-8 bytes appear before or after __profilin" do
      store = Rack::MiniProfiler::MemoryStore.new
      token = store.allowed_tokens.first
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Rack::MiniProfiler.config.authorization_mode = :allow_authorized

      encoded_value = "p%3Dt%2Cdp%3Dt%2Cbt%3D1%2Ca%3D#{token}"
      headers = [
        "\xFF; __profilin=bt=1".dup.force_encoding(Encoding::UTF_8),
        "__profilin=bt=1; other=\xFF".dup.force_encoding(Encoding::UTF_8),
        "\xFF; __profilin=#{encoded_value}".dup.force_encoding(Encoding::UTF_8),
        "__profilin=#{encoded_value}; other=\xFF".dup.force_encoding(Encoding::UTF_8),
        "\xFF; __profilin=#{encoded_value}".b,
        "__profilin=#{encoded_value}; other=\xFF".b,
      ]

      headers.each do |header|
        rack_error = nil
        rack_val =
          begin
            Rack::Request.new({ "HTTP_COOKIE" => header }).cookies["__profilin"]
          rescue StandardError => e
            rack_error = e
            nil
          end

        if rack_error
          expect { described_class.new({ "HTTP_COOKIE" => header }, store, now) }.to raise_error(
            rack_error.class,
          )
        else
          settings = described_class.new({ "HTTP_COOKIE" => header }, store, now)
          actual = settings.instance_variable_get(:@cookie)
          expect(actual).to eq(rack_val)
          if rack_val && rack_val.valid_encoding?
            expect(settings.backtrace_full?).to be(true)
            expect(settings.disable_profiling?).to eq(rack_val.include?("dp=t"))
            expect(settings.has_valid_cookie?).to eq(rack_val.include?("a=#{token}"))
          else
            expect(settings.backtrace_full?).to be(false)
            expect(settings.disable_profiling?).to be(false)
            expect(settings.has_valid_cookie?).to be(false)
          end
        end
      end

      # Verify invalid-encoding UTF-8 headers explicitly delegate to Rack::Request#cookies
      invalid_header = "__profilin=bt=1; other=\xFF".dup.force_encoding(Encoding::UTF_8)
      expect(Rack::Request).to receive(:new).once.and_call_original
      begin
        described_class.new({ "HTTP_COOKIE" => invalid_header }, store, now)
      rescue ArgumentError
        # Expected on Rack versions whose cookie header regexp rejects invalid UTF-8
      end
    ensure
      Rack::MiniProfiler.reset_config
    end
  end
end
