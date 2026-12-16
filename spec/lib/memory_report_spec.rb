# frozen_string_literal: true

require "objspace"

describe Rack::MiniProfiler::MemoryReport do
  describe ".options" do
    def options(params, **kwargs)
      described_class.options(
        { "QUERY_STRING" => Rack::Utils.build_nested_query(params) },
        **kwargs,
      )
    end

    it "accepts ordinary filters unchanged and caps top separately for each mode" do
      params = {
        "memory_profiler_ignore_files" => "\\Aspec/",
        "memory_profiler_allow_files" => %w[app/ lib/],
        "memory_profiler_top" => "2000",
      }
      expect(options(params)).to eq(ignore_files: "\\Aspec/", allow_files: %w[app/ lib/], top: 1000)
      expect(options(params, async: true)).to eq(
        ignore_files: "\\Aspec/",
        allow_files: %w[app/ lib/],
        top: 100,
      )
      expect(options(params.merge("memory_profiler_top" => "55"))[:top]).to eq(55)
      expect(options({})).not_to have_key(:top)
    end

    it "bounds filter bytes both individually and combined, including allow separators" do
      max = described_class::MAX_PATTERN_BYTES
      prefix = "memory_profiler_"
      [
        { "ignore_files" => "é" * (max / 2 + 1) },
        { "allow_files" => "x" * (max + 1) },
        { "ignore_files" => "x" * (max / 2), "allow_files" => ["z" * (max / 2), ""] },
      ].each do |params|
        params = params.transform_keys { |key| prefix + key }
        expect(options(params)).to be_nil
        expect(options(params, async: true)).to be_nil
      end
    end

    it "rejects non-linear filters, including the pattern compiled from an allow array" do
      skip "regexp linearity predicate unavailable" unless Regexp.respond_to?(:linear_time?)

      [
        { "memory_profiler_ignore_files" => '(app)\1' },
        { "memory_profiler_allow_files" => ["(app)", '\1'] },
      ].each do |params|
        expect(options(params)).to be_nil
        expect(options(params, async: true)).to be_nil
      end
    end

    it "returns nil for malformed escapes, conflicting parameter types, and Rack depth limits" do
      [
        "memory_profiler_allow_files=%XX",
        "memory_profiler_allow_files[path]=app&memory_profiler_allow_files[]=lib",
        "memory_profiler_allow_files#{"[path]" * 512}=app",
      ].each { |query| expect(described_class.options({ "QUERY_STRING" => query })).to be_nil }
    end
  end

  describe ".format_sync" do
    it "uses the gem's default pretty_print options and has more room than async reports" do
      report = double("memory profiler results")
      text = "Allocated String Report\n" + "x" * described_class::MAX_BYTES + "\n"
      expect(report).to receive(:pretty_print).with(kind_of(StringIO)) { |io| io.write(text) }

      expect(described_class.format_sync(report)).to eq(text)
    end

    it "does not return an oversized partial report" do
      stub_const("#{described_class}::SYNC_MAX_BYTES", 10)
      report = double("memory profiler results")
      allow(report).to receive(:pretty_print) do |io|
        io.puts "first"
        io.puts "second"
        raise "wrote past the bound"
      end

      expect(described_class.format_sync(report)).to be_nil
    end
  end

  describe ".capture" do
    it "restores a disabled GC after the gem succeeds or fails" do
      stub_const(
        "MemoryProfiler",
        Class.new do
          def self.report(_options)
            yield
          ensure
            GC.enable # The real gem also enables GC on its way out.
          end
        end,
      )

      GC.disable
      described_class.capture({}) { nil }
      expect(GC.disable).to be(true)
      expect { described_class.capture({}) { raise TypeError, "app failed" } }.to raise_error(
        TypeError,
        "app failed",
      )
      expect(GC.enable).to be(true)
    ensure
      GC.enable
    end

    it "restores GC and stops tracing on a non-local exit" do
      stub_const(
        "MemoryProfiler",
        Class.new do
          def self.report(_options)
            GC.disable
            ObjectSpace.trace_object_allocations_start
            yield
          end
        end,
      )
      expect(ObjectSpace).to receive(:trace_object_allocations_stop).once.and_call_original

      result = catch(:done) { described_class.capture({}) { throw :done, :app_result } }
      expect(result).to eq(:app_result)
      expect(GC.enable).to be(false)
      expect(described_class::LOCK).not_to be_locked
    ensure
      GC.enable
    end
  end
end
