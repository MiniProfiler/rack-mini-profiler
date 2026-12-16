# frozen_string_literal: true

describe Rack::MiniProfiler::GCProfiler do
  before :each do
    @app = ->(_env) { [200, {}, ["ok"]] }
    @env = {}
    @profiler = Rack::MiniProfiler::GCProfiler.new
  end

  describe "#profile_gc" do
    it 'doesn\'t leave the GC enabled if it was disabled previously' do
      GC.disable

      expect { @profiler.profile_gc(@app, @env) }.to_not change { GC.disable }
    ensure
      GC.enable
    end

    it "keeps the GC enabled if it was enabled previously" do
      expect { @profiler.profile_gc(@app, @env) }.to_not change { GC.enable }
    end

    it "restores GC and releases the capture lock when the app raises" do
      expect(@app).to receive(:call).once.and_raise(ArgumentError, "app failed")

      expect { @profiler.profile_gc(@app, @env) }.to raise_error(ArgumentError, "app failed")
      expect(GC.enable).to be(false)
      expect(@profiler.profile_gc(->(_env) { [200, {}, ["ok"]] }, @env).first).to eq(200)
    end

    it "releases the lock without changing GC if setup fails before disabling it" do
      GC.disable
      allow(GC).to receive(:start).and_raise("setup failed")
      expect(@app).not_to receive(:call)

      expect { @profiler.profile_gc(@app, @env) }.to raise_error("setup failed")
      expect(GC.enable).to be(true)
      expect(Rack::MiniProfiler::MemoryReport::LOCK).not_to be_locked
    ensure
      GC.enable
    end

    it "does not call the app or change GC when the lock is held by the current thread" do
      expect(GC).not_to receive(:start)
      expect(GC).not_to receive(:disable)
      expect(GC).not_to receive(:enable)
      expect(@app).not_to receive(:call)
      discard = -> { raise "discard was called" }

      Rack::MiniProfiler::MemoryReport::LOCK.synchronize do
        expect(@profiler.profile_gc(@app, @env, discard: discard)).to be_nil
      end
    end

    it "blocks concurrent GC and memory captures without changing the running capture's GC state" do
      started = Queue.new
      release = Queue.new
      app = ->(_env) do
        started << true
        release.pop(timeout: 5)
        [200, {}, ["ok"]]
      end
      worker = Thread.new { @profiler.profile_gc(app, @env) }
      begin
        expect(started.pop(timeout: 5)).to be(true)
        expect(@app).not_to receive(:call)
        expect(described_class.new.profile_gc(@app, @env)).to be_nil
        expect(GC.disable).to be(true)
        expect(Rack::MiniProfiler::MemoryReport.capture({}) { @app.call(@env) }).to be_nil
        expect(GC.disable).to be(true)
      ensure
        release << true
        worker.join
      end
      expect(worker.value.first).to eq(200)
      expect(GC.enable).to be(false)
    end

    it "keeps ordinary string rows and truncates the string section by bytes" do
      stub_const("#{described_class}::MAX_STRING_STATS_BYTES", 64)
      allow(@profiler).to receive(:analyze_strings).and_return("small" => 3, ("é" * 20) => 2)
      _, _, body = @profiler.profile_gc(@app, @env)

      rows = body.join.split("String stats:\n------------\n", 2).last
      expect(rows).to eq("3 : small\n[String stats truncated]\n")
      expect(rows.bytesize).to be <= 64
    end

    it "prints ordinary string stats unchanged in frequency order" do
      allow(@profiler).to receive(:analyze_strings).and_return("one" => 1, "two" => 2)
      _, _, body = @profiler.profile_gc(@app, @env)

      expect(body.join).to end_with("String stats:\n------------\n2 : two\n1 : one\n")
    end

    it "returns the original response without closing the body or analyzing when discarded" do
      counting_body =
        Struct.new(:chunks, :closes) do
          def each(&block)
            chunks.each(&block)
          end

          def close
            self.closes += 1
          end
        end

      body = counting_body.new(["app body"], 0)
      response = [201, { "content-type" => "text/html" }, body]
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

    it "restores disabled GC state when discarded" do
      GC.disable
      expect { @profiler.profile_gc(@app, @env, discard: -> { true }) }.to_not change { GC.disable }
    ensure
      GC.enable
    end

    it "closes the response body once when not discarded" do
      counting_body =
        Struct.new(:chunks, :closes) do
          def each(&block)
            chunks.each(&block)
          end

          def close
            self.closes += 1
          end
        end

      body = counting_body.new(["app body"], 0)
      app = ->(_env) { [200, { "content-type" => "text/html" }, body] }

      status, headers, report_body = @profiler.profile_gc(app, @env, discard: -> { false })
      expect(status).to eq(200)
      expect(headers[Rack::CONTENT_TYPE]).to eq("text/plain")
      expect(report_body.join).to include("ObjectSpace delta caused by request:")
      expect(body.closes).to eq(1)
    end
  end

  describe "direct object analysis" do
    before { require "objspace" }

    it "analyzes strings, growth, and initial state without calling ObjectSpace._id2ref" do
      existing = +"existing"
      added_a = +"hello"
      added_b = +"hello"
      other = Object.new

      ids_before = { existing.__id__ => existing }.compare_by_identity
      ids_after = {
        existing.__id__ => existing,
        added_a.__id__ => added_a,
        added_b.__id__ => added_b,
        other.__id__ => other,
      }.compare_by_identity

      expect(ObjectSpace).not_to receive(:_id2ref)

      expect(@profiler.analyze_strings(ids_before, ids_after)).to eq("hello" => 2)
      new_count, new_bytes = @profiler.analyze_growth(ids_before, ids_after)
      expect(new_count).to eq(3)
      expect(new_bytes).to eq(
        ObjectSpace.memsize_of(added_a) + ObjectSpace.memsize_of(added_b) +
          ObjectSpace.memsize_of(other),
      )

      initial_count, initial_bytes = @profiler.analyze_initial_state(ids_before)
      expect(initial_count).to eq(1)
      expect(initial_bytes).to eq(ObjectSpace.memsize_of(existing))
    end
  end
end
