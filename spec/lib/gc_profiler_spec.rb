# frozen_string_literal: true

describe Rack::MiniProfiler::GCProfiler do
  before :each do
    @app = lambda do |env|
      env
    end
    @env = {}
    @profiler = Rack::MiniProfiler::GCProfiler.new
  end

  describe '#profile_gc' do
    it 'doesn\'t leave the GC enabled if it was disabled previously' do
      GC.disable

      expect {
        @profiler.profile_gc(@app, @env)
      }.to_not change { GC.disable }

      # Let's re-enable the GC for the rest of the test suite
      GC.enable
    end

    it 'keeps the GC enabled if it was enabled previously' do
      expect {
        @profiler.profile_gc(@app, @env)
      }.to_not change { GC.enable }
    end

    it 'returns the original response without closing the body or analyzing when discarded' do
      counting_body = Struct.new(:chunks, :closes) do
        def each(&block)
          chunks.each(&block)
        end

        def close
          self.closes += 1
        end
      end

      body = counting_body.new(['app body'], 0)
      response = [201, { 'content-type' => 'text/html' }, body]
      app = ->(_env) { response }

      expect(@profiler).not_to receive(:diff_object_stats)
      expect(@profiler).not_to receive(:analyze_strings)
      expect(@profiler).not_to receive(:analyze_growth)
      expect(@profiler).not_to receive(:analyze_initial_state)

      result = @profiler.profile_gc(app, @env, discard: -> { true })
      expect(result).to equal(response)
      expect(body.closes).to eq(0)
      expect(GC.enable).to be(false)
    end

    it 'restores disabled GC state when discarded' do
      GC.disable
      expect {
        @profiler.profile_gc(@app, @env, discard: -> { true })
      }.to_not change { GC.disable }
    ensure
      GC.enable
    end

    it 'closes the response body once when not discarded' do
      counting_body = Struct.new(:chunks, :closes) do
        def each(&block)
          chunks.each(&block)
        end

        def close
          self.closes += 1
        end
      end

      body = counting_body.new(['app body'], 0)
      app = ->(_env) { [200, { 'content-type' => 'text/html' }, body] }

      status, headers, report_body = @profiler.profile_gc(app, @env, discard: -> { false })
      expect(status).to eq(200)
      expect(headers[Rack::CONTENT_TYPE]).to eq('text/plain')
      expect(report_body.join).to include('ObjectSpace delta caused by request:')
      expect(body.closes).to eq(1)
    end
  end
end
