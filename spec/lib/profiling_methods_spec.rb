# frozen_string_literal: true

require "spec_helper"
require "net/http"
require "rails"
require File.expand_path("../../lib/mini_profiler_rails/railtie", __dir__)

describe Rack::MiniProfiler::ProfilingMethods do
  after do
    Rack::MiniProfiler.current = nil
    Rack::MiniProfiler.deauthorize_request
    Process.back_to_normal
  end

  describe "#counter" do
    it "returns block value without reading the monotonic clock when current is nil" do
      Rack::MiniProfiler.current = nil
      expect(Process).not_to receive(:clock_gettime)

      expect(Rack::MiniProfiler.counter("redis") { :ok }).to eq(:ok)
    end

    it "returns nil without reading the monotonic clock when current is nil and no block is given" do
      Rack::MiniProfiler.current = nil
      expect(Process).not_to receive(:clock_gettime)

      expect(Rack::MiniProfiler.counter("redis", 12.5)).to be_nil
    end

    it "records custom timing when current is present and authorized" do
      Rack::MiniProfiler.authorize_request
      context = Rack::MiniProfiler.create_current
      Process.clock_set(1.0)

      result =
        Rack::MiniProfiler.counter("Redis", commands: 10) do
          Process.clock_set(1.025)
          :pipelined
        end

      expect(result).to eq(:pipelined)
      stats = context.page_struct[:custom_timing_stats]["Redis"]
      expect(stats[:count]).to eq(10)
      expect(stats[:duration]).to be_within(0.01).of(25.0)
    end

    it "still times the block when authorization happens inside the block" do
      Rack::MiniProfiler.deauthorize_request
      context = Rack::MiniProfiler.create_current
      Process.clock_set(2.0)

      result =
        Rack::MiniProfiler.counter("auth") do
          Process.clock_set(2.015)
          Rack::MiniProfiler.authorize_request
          :authorized_inside
        end

      expect(result).to eq(:authorized_inside)
      stats = context.page_struct[:custom_timing_stats]["auth"]
      expect(stats[:count]).to eq(1)
      expect(stats[:duration]).to be_within(0.01).of(15.0)
    end

    it "does not record custom timing when current is present but unauthorized" do
      Rack::MiniProfiler.deauthorize_request
      context = Rack::MiniProfiler.create_current

      expect(Rack::MiniProfiler.counter("redis") { :unauth }).to eq(:unauth)
      expect(context.page_struct[:custom_timing_stats]).to be_empty
    end

    it "returns block value safely when the block clears current" do
      Rack::MiniProfiler.authorize_request
      Rack::MiniProfiler.create_current

      result =
        Rack::MiniProfiler.counter("redis") do
          Rack::MiniProfiler.current = nil
          :cleared
        end

      expect(result).to eq(:cleared)
    end
  end

  describe "Net::HTTP patch" do
    let(:fake_http_class) do
      Class.new do
        attr_reader :calls

        def request(req, body = nil)
          (@calls ||= []) << [req, body, block_given? ? yield(:response) : nil]
          :ok
        end
      end
    end

    [false, true].each do |use_prepend|
      context "with #{use_prepend ? "prepend" : "alias_method"} patch" do
        let(:http) { fake_http_class.new }

        before do
          stub_const("Net::HTTP", fake_http_class)
          stub_const("Rack::MINI_PROFILER_PREPEND_NET_HTTP_PATCH", true) if use_prepend
          load File.expand_path("../../lib/patches/net_patches.rb", __dir__)
        end

        after do
          if use_prepend && defined?(::NetHTTPWithMiniProfiler)
            Object.send(:remove_const, :NetHTTPWithMiniProfiler)
          end
        end

        it "bypasses step and request metadata when unprofiled" do
          Rack::MiniProfiler.current = nil
          request = double("unprofiled_request")
          expect(request).not_to receive(:method)
          expect(request).not_to receive(:path)
          expect(Rack::MiniProfiler).not_to receive(:step)

          expect(http.request(request, "payload") { |r| [:yielded, r] }).to eq(:ok)
          expect(http.calls).to eq([[request, "payload", %i[yielded response]]])
        end

        it "wraps request in a step and forwards arguments and block when profiled" do
          context = Rack::MiniProfiler.create_current
          request = double("profiled_request", method: "POST", path: "/items")

          expect(http.request(request, "body") { |r| [:yielded, r] }).to eq(:ok)
          expect(http.calls).to eq([[request, "body", %i[yielded response]]])
          expect(context.current_timer.children.map(&:name)).to eq(["Net::HTTP POST /items"])
        end
      end
    end
  end

  describe "Rack::MiniProfilerRails.subscribe" do
    it "passes the subscriber block directly to ActiveSupport::Notifications.monotonic_subscribe" do
      handler = proc { |name, start, finish, id, payload| [name, start, finish, id, payload] }
      captured = nil
      allow(ActiveSupport::Notifications).to receive(:monotonic_subscribe) do |event, &blk|
        captured = [event, blk]
      end

      Rack::MiniProfilerRails.subscribe("test.event", &handler)

      expect(captured[0]).to eq("test.event")
      expect(captured[1]).to equal(handler)
    end
  end
end
