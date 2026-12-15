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
end
