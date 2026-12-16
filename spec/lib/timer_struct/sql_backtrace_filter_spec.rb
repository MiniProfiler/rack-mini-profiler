# frozen_string_literal: true

describe Rack::MiniProfiler::TimerStruct::Sql, "backtrace filtering" do
  def reference_filter(frames, remove:, includes:, ignores:, full_backtrace: false)
    return frames.map { |f| "#{f}\n" }.join if full_backtrace

    remove_empty = String === remove && remove.empty?
    out = +""
    frames.each do |frame|
      line = frame.to_s
      line = line.gsub(remove, "") if remove && !remove_empty
      next if includes && includes.none? { |regex| regex.match?(line) }
      next if ignores && ignores.any? { |regex| regex.match?(line) }
      out << line << "\n"
    end
    out
  end

  def make_location(path, lineno, method_name: nil)
    if method_name
      klass = Class.new
      klass.class_eval("def #{method_name}; caller_locations(0, 1).first; end", path, lineno)
      klass.new.public_send(method_name)
    else
      eval("caller_locations(0, 1).first", binding, path, lineno)
    end
  end

  def make_stubbed_location(path:, label:, to_s:)
    loc = caller_locations(0, 1).first
    allow(loc).to receive_messages(path: path, label: label, to_s: to_s)
    loc
  end

  def build_sample_locations
    helper_loc = make_location("/project/app/models/book.rb", 12, method_name: :helper_method)
    special_loc = make_location("/gems/other.rb", 18, method_name: :special_fn)
    dynamic_klass = Class.new { define_method(:"x\napp/defined") { caller_locations(0, 1).first } }
    defined_loc = dynamic_klass.new.public_send(:"x\napp/defined")

    [
      make_location("/gems/activerecord/lib/base.rb", 10),
      make_stubbed_location(
        path: "/gems/foo.rb",
        label: "normal_method",
        to_s: "/gems/foo.rb:10:in 'normal_method'",
      ),
      make_stubbed_location(
        path: "/gems/foo.rb",
        label: "x\napp/dynamic",
        to_s: "/gems/foo.rb:20:in 'x\napp/dynamic'",
      ),
      make_stubbed_location(
        path: "/gems/foo.rb",
        label: "x\napp/ignored/dynamic",
        to_s: "/gems/foo.rb:30:in 'x\napp/ignored/dynamic'",
      ),
      make_location("/project/app/models/book.rb", 42),
      helper_loc,
      special_loc,
      defined_loc,
      make_location("/project/app/ignored/tracer.rb", 5),
      make_location("/project/lib/custom_query.rb", 7),
      make_location("/project/config/routes.rb", 3),
      make_location("/project/test/book_test.rb", 9),
      make_location("/project/APP/upper.rb", 14),
      make_location("/project/project/app/dup.rb", 15),
      make_location("/project:1/app/colon.rb", 21),
      make_location("C:/project/app/win.rb", 22),
      make_location("/gems/nl\napp/path_nl.rb", 25),
      make_location("/project/app/café.rb", 27),
      make_stubbed_location(
        path: nil,
        label: "nil_path",
        to_s: "app/from_nil_path.rb:1:in 'nil_path'",
      ),
      make_stubbed_location(
        path: "/project/app/plain.rb",
        label: "plain",
        to_s: "/project/app/plain.rb",
      ),
    ]
  end

  let(:config) { Rack::MiniProfiler::Config.default }
  let(:page) { Rack::MiniProfiler::TimerStruct::Page.new({}) }
  let(:request) { Rack::MiniProfiler::TimerStruct::Request.createRoot("request", page) }

  before { allow(Rack::MiniProfiler).to receive(:config).and_return(config) }

  describe "equivalence against straightforward reference implementation" do
    configs = {
      "Rails caret includes + string remove" => {
        remove: "/project/",
        includes: [%r{^/?(app|config|lib|test)}],
        ignores: nil,
      },
      "backslash-A includes + string remove" => {
        remove: "/project/",
        includes: [%r{\A/?(app|config|lib|test)}],
        ignores: nil,
      },
      "mixed caret and backslash-A includes" => {
        remove: "/project/",
        includes: [%r{^/?app/}, %r{\A/?lib/}],
        ignores: nil,
      },
      "case-insensitive caret includes" => {
        remove: "/project/",
        includes: [%r{^/?(app|lib)}i],
        ignores: nil,
      },
      "string remove without trailing slash" => {
        remove: "/project",
        includes: [%r{^/?(app|config|lib|test)}],
        ignores: nil,
      },
      "string remove with colon" => {
        remove: "/project:1/",
        includes: [%r{^/?(app|config|lib|test)}],
        ignores: [%r{^/?app/ignored/}],
      },
      "Windows drive string remove with colon" => {
        remove: "C:/project/",
        includes: [%r{\A/?app/}],
        ignores: nil,
      },
      "Regexp remove" => {
        remove: %r{\A/project/},
        includes: [%r{^/?(app|config|lib|test)}],
        ignores: [%r{^/?app/ignored/}],
      },
      "unanchored Regexp remove" => {
        remove: %r{/project},
        includes: [%r{^/?app/}],
        ignores: nil,
      },
      "nil remove + caret includes" => {
        remove: nil,
        includes: [%r{^/?(project|app)}],
        ignores: nil,
      },
      "empty string remove + backslash-A includes" => {
        remove: "",
        includes: [%r{\A/?(project|app)}],
        ignores: nil,
      },
      "includes nil + safe caret and unanchored ignores" => {
        remove: "/project/",
        includes: nil,
        ignores: [%r{^/?app/ignored/}, %r{/gems/}],
      },
      "includes nil + safe and unsafe ignores" => {
        remove: "/project/",
        includes: nil,
        ignores: [%r{^/?app/ignored/}, /\.rb$/, /\bhelper_method\b/],
      },
      "caret includes + safe and unsafe ignores" => {
        remove: "/project/",
        includes: [%r{^/?(app|config|lib|test)}],
        ignores: [%r{^/?app/ignored/}, /\bhelper_method\b/, /\.rb$/],
      },
      "backslash-A includes + safe and unsafe ignores" => {
        remove: "/project/",
        includes: [%r{\A/?(app|config|lib|test)}],
        ignores: [%r{\A/?app/ignored/}, /\bhelper_method\b/, /\.rb$/],
      },
      "empty includes array rejects all frames" => {
        remove: "/project/",
        includes: [],
        ignores: nil,
      },
      "empty ignores array is a no-op" => {
        remove: "/project/",
        includes: [%r{\A/?(app|lib)}],
        ignores: [],
      },
      "unsafe includes with alternation + safe ignores" => {
        remove: "/project/",
        includes: [/^nope|special_fn/, /book/],
        ignores: [%r{/gems/activerecord/}, /\bhelper_method\b/],
      },
      "possessive ignores + nil includes" => {
        remove: "/project/",
        includes: nil,
        ignores: [%r{\A(?:[^:]+:)*+app/}, /\.rb(?::\d)?+\b/],
      },
      "case-insensitive safe ignore" => {
        remove: "/project/",
        includes: [%r{^/?app/}i],
        ignores: [%r{^/?app/upper}i],
      },
      "nil remove, nil includes, nil ignores" => {
        remove: nil,
        includes: nil,
        ignores: nil,
      },
    }

    configs.each do |description, opts|
      it "matches reference output on cold and warm cache for #{description}" do
        locations = build_sample_locations
        strings = locations.map(&:to_s)
        config.backtrace_remove = opts[:remove]
        config.backtrace_includes = opts[:includes]
        config.backtrace_ignores = opts[:ignores]
        config.backtrace_threshold_ms = 0

        expected = reference_filter(locations, **opts)

        allow(Kernel).to receive(:caller_locations).and_return(locations)
        allow(Kernel).to receive(:caller).and_return(strings)

        # Cold cache via Sql.new
        sql_cold = described_class.new("SELECT 1", 10, page, nil)
        expect(sql_cold[:stack_trace_snippet]).to eq(expected)

        # Warm cache via Sql.new
        sql_warm = described_class.new("SELECT 1", 10, page, nil)
        expect(sql_warm[:stack_trace_snippet]).to eq(expected)

        # Via add_wait_duration with Location frames
        sql_wait_loc = request.add_sql("SELECT 1", 10, page, nil, true)
        sql_wait_loc.add_wait_duration(1, first_fetch: true, backtrace: locations)
        expect(sql_wait_loc[:stack_trace_snippet]).to eq(expected)

        # Via add_wait_duration with String frames
        sql_wait_str = request.add_sql("SELECT 1", 10, page, nil, true)
        sql_wait_str.add_wait_duration(1, first_fetch: true, backtrace: strings)
        expect(sql_wait_str[:stack_trace_snippet]).to eq(expected)

        # Via add_wait_duration with mixed Location and String frames
        mixed = locations.each_with_index.map { |loc, idx| idx.even? ? loc : loc.to_s }
        sql_wait_mixed = request.add_sql("SELECT 1", 10, page, nil, true)
        sql_wait_mixed.add_wait_duration(1, first_fetch: true, backtrace: mixed)
        expect(sql_wait_mixed[:stack_trace_snippet]).to eq(expected)
      end
    end

    it "matches reference output for full_backtrace in Sql.new and add_wait_duration" do
      locations = build_sample_locations
      strings = locations.map(&:to_s)
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [%r{^/?app/}]
      config.backtrace_ignores = [%r{/gems/}]

      expected =
        reference_filter(
          locations,
          remove: config.backtrace_remove,
          includes: config.backtrace_includes,
          ignores: config.backtrace_ignores,
          full_backtrace: true,
        )

      allow(Kernel).to receive(:caller).and_return(strings)
      sql = described_class.new("SELECT 1", 10, page, nil, nil, false, true)
      expect(sql[:stack_trace_snippet]).to eq(expected)

      sql_wait = request.add_sql("SELECT 1", 10, page, nil, true)
      sql_wait.add_wait_duration(1, first_fetch: true, backtrace: locations, full_backtrace: true)
      expect(sql_wait[:stack_trace_snippet]).to eq(expected)
    end
  end

  describe "prefilter work avoidance and label-newline edge cases" do
    it "avoids both to_s and label on rejected frames for backslash-A includes" do
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [%r{\A/?(app|config|lib|test)}]

      gem_loc = make_location("/gems/activerecord/lib/base.rb", 10)
      app_loc = make_location("/project/app/models/book.rb", 42)
      allow(gem_loc).to receive(:to_s).and_call_original
      allow(gem_loc).to receive(:label).and_call_original
      allow(app_loc).to receive(:to_s).and_call_original
      allow(app_loc).to receive(:label).and_call_original
      allow(Kernel).to receive(:caller_locations).and_return([gem_loc, app_loc])

      2.times do
        sql = described_class.new("SELECT 1", 10, page, nil)
        expect(sql[:stack_trace_snippet]).to start_with("app/models/book.rb:42:")
      end

      expect(gem_loc).not_to have_received(:to_s)
      expect(gem_loc).not_to have_received(:label)
      expect(app_loc).not_to have_received(:label)
      expect(app_loc).to have_received(:to_s).twice
    end

    it "skips label check on matched app frames and path-ignored frames for caret includes" do
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [%r{^/?(app|config|lib|test)}]
      config.backtrace_ignores = [%r{^/?app/ignored/}]

      app_loc = make_location("/project/app/models/book.rb", 42)
      ignored_loc = make_location("/project/app/ignored/tracer.rb", 5)
      gem_loc = make_location("/gems/activerecord/lib/base.rb", 10)

      [app_loc, ignored_loc, gem_loc].each do |loc|
        allow(loc).to receive(:to_s).and_call_original
        allow(loc).to receive(:label).and_call_original
      end
      allow(Kernel).to receive(:caller_locations).and_return([gem_loc, ignored_loc, app_loc])

      sql = described_class.new("SELECT 1", 10, page, nil)

      expect(sql[:stack_trace_snippet]).to start_with("app/models/book.rb:42:")
      expect(app_loc).not_to have_received(:label)
      expect(ignored_loc).not_to have_received(:label)
      expect(ignored_loc).not_to have_received(:to_s)
      expect(gem_loc).to have_received(:label).once
      expect(gem_loc).not_to have_received(:to_s)
    end

    it "still matches a caret include on a newline label even after the same path was cached as skipped" do
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [%r{^/?(app|config)}]

      normal_loc =
        make_stubbed_location(
          path: "/gems/shared.rb",
          label: "ordinary",
          to_s: "/gems/shared.rb:10:in 'ordinary'",
        )
      newline_loc =
        make_stubbed_location(
          path: "/gems/shared.rb",
          label: "outer\napp/dynamic_method",
          to_s: "/gems/shared.rb:20:in 'outer\napp/dynamic_method'",
        )

      allow(Kernel).to receive(:caller_locations).and_return([normal_loc])
      first = described_class.new("SELECT 1", 10, page, nil)
      expect(first[:stack_trace_snippet]).to eq("")

      allow(Kernel).to receive(:caller_locations).and_return([normal_loc, newline_loc])
      second = described_class.new("SELECT 1", 10, page, nil)
      expect(second[:stack_trace_snippet]).to eq(
        "/gems/shared.rb:20:in 'outer\napp/dynamic_method'\n",
      )
    end

    it "preserves fixed-encoding incompatibility errors for caret regexes on UTF-8 paths" do
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [Regexp.new("^app".b, Regexp::FIXEDENCODING)]

      utf8_loc = make_location("/project/app/café.rb", 10)
      allow(Kernel).to receive(:caller_locations).and_return([utf8_loc])

      sql = described_class.new("SELECT 1", 10, page, nil)
      expect(sql[:stack_trace_snippet]).to be_nil
    end
  end

  describe "config cache invalidation and bounded path cache" do
    it "invalidates cached options and path verdicts when remove, includes, or ignores change" do
      app_loc = make_location("/project/app/models/book.rb", 10)
      lib_loc = make_location("/project/lib/tool.rb", 20)
      other_loc = make_location("/other/app/models/user.rb", 30)
      frames = [app_loc, lib_loc, other_loc]
      allow(Kernel).to receive(:caller_locations).and_return(frames)
      allow(Kernel).to receive(:caller).and_return(frames.map(&:to_s))

      # Initial config
      config.backtrace_remove = +"/project/"
      config.backtrace_includes = [%r{\A/?app/}]
      config.backtrace_ignores = nil
      opts1 = described_class.backtrace_filter_options(config)
      sql1 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql1[:stack_trace_snippet]).to eq(
        reference_filter(
          frames,
          remove: config.backtrace_remove,
          includes: config.backtrace_includes,
          ignores: config.backtrace_ignores,
        ),
      )
      expect(described_class.backtrace_filter_options(config)).to equal(opts1)

      # Swap backtrace_includes object
      config.backtrace_includes = [%r{\A/?lib/}]
      opts2 = described_class.backtrace_filter_options(config)
      expect(opts2).not_to equal(opts1)
      sql2 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql2[:stack_trace_snippet]).to include("lib/tool.rb:20")
      expect(sql2[:stack_trace_snippet]).not_to include("app/models/book.rb")

      # In-place mutation of backtrace_includes (<<)
      config.backtrace_includes << %r{\A/?app/}
      sql3 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql3[:stack_trace_snippet]).to include("lib/tool.rb:20")
      expect(sql3[:stack_trace_snippet]).to include("app/models/book.rb:10")

      # Swap backtrace_remove object
      config.backtrace_remove = "/other/"
      sql4 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql4[:stack_trace_snippet]).to include("app/models/user.rb:30")
      expect(sql4[:stack_trace_snippet]).not_to include("app/models/book.rb")

      # In-place mutation of backtrace_remove (<<)
      config.backtrace_remove = +"/project"
      described_class.new("SELECT 1", 10, page, nil)
      config.backtrace_remove << "/"
      sql5 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql5[:stack_trace_snippet]).to start_with("app/models/book.rb:10:")

      # Swap backtrace_ignores object and mutate in place
      config.backtrace_ignores = [%r{\A/?lib/}]
      sql6 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql6[:stack_trace_snippet]).not_to include("lib/tool.rb")
      expect(sql6[:stack_trace_snippet]).to include("app/models/book.rb:10")

      config.backtrace_ignores << %r{\A/?app/}
      sql7 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql7[:stack_trace_snippet]).to eq("")

      # Switch to Regexp remove (disables prefilter)
      config.backtrace_remove = %r{\A/other/}
      config.backtrace_ignores = nil
      sql8 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql8[:stack_trace_snippet]).to include("app/models/user.rb:30")
    end

    it "invalidates a warm cache on same-size in-place mutations and Regexp replacements" do
      app_loc = make_location("/project/app/models/book.rb", 10)
      upper_loc = make_location("/project/APP/upper.rb", 15)
      lib_loc = make_location("/project/lib/tool.rb", 20)
      other_loc = make_location("/other12/app/models/user.rb", 30)
      frames = [app_loc, upper_loc, lib_loc, other_loc]
      allow(Kernel).to receive(:caller_locations).and_return(frames)
      allow(Kernel).to receive(:caller).and_return(frames.map(&:to_s))

      # Warm cache with mutable String remove and 1-element Array includes
      config.backtrace_remove = +"/project/"
      config.backtrace_includes = [%r{\A/?app/}]
      config.backtrace_ignores = nil
      opts_initial = described_class.backtrace_filter_options(config)
      sql_initial = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_initial[:stack_trace_snippet]).to eq(
        reference_filter(
          frames,
          remove: config.backtrace_remove,
          includes: config.backtrace_includes,
          ignores: config.backtrace_ignores,
        ),
      )
      expect(opts_initial.path_cache[app_loc.path]).to eq(
        described_class.const_get(:VERDICT_KEEP_INCLUDES_CHECKED),
      )

      # Same-size Array#[]= mutation on backtrace_includes
      config.backtrace_includes[0] = %r{\A/?lib/}
      opts_after_aset = described_class.backtrace_filter_options(config)
      expect(opts_after_aset).not_to equal(opts_initial)
      sql_after_aset = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_after_aset[:stack_trace_snippet]).to eq(
        reference_filter(
          frames,
          remove: config.backtrace_remove,
          includes: config.backtrace_includes,
          ignores: config.backtrace_ignores,
        ),
      )
      expect(sql_after_aset[:stack_trace_snippet]).to include("lib/tool.rb:20")
      expect(sql_after_aset[:stack_trace_snippet]).not_to include("app/models/book.rb")

      # Same-size Array#replace mutation on backtrace_includes
      config.backtrace_includes.replace([%r{\A/?app/}])
      opts_after_replace = described_class.backtrace_filter_options(config)
      expect(opts_after_replace).not_to equal(opts_after_aset)
      sql_after_replace = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_after_replace[:stack_trace_snippet]).to eq(
        reference_filter(
          frames,
          remove: config.backtrace_remove,
          includes: config.backtrace_includes,
          ignores: config.backtrace_ignores,
        ),
      )
      expect(sql_after_replace[:stack_trace_snippet]).to include("app/models/book.rb:10")
      expect(sql_after_replace[:stack_trace_snippet]).not_to include("lib/tool.rb")

      # Regexp replacement with same array size and source, differing only in options (i flag)
      config.backtrace_includes[0] = %r{\A/?app/}i
      opts_after_flags = described_class.backtrace_filter_options(config)
      expect(opts_after_flags).not_to equal(opts_after_replace)
      sql_after_flags = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_after_flags[:stack_trace_snippet]).to eq(
        reference_filter(
          frames,
          remove: config.backtrace_remove,
          includes: config.backtrace_includes,
          ignores: config.backtrace_ignores,
        ),
      )
      expect(sql_after_flags[:stack_trace_snippet]).to include("APP/upper.rb:15")

      # Equal-length String#replace on backtrace_remove (both 9 bytes)
      config.backtrace_remove.replace("/other12/")
      opts_after_str_replace = described_class.backtrace_filter_options(config)
      expect(opts_after_str_replace).not_to equal(opts_after_flags)
      sql_after_str_replace = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_after_str_replace[:stack_trace_snippet]).to eq(
        reference_filter(
          frames,
          remove: config.backtrace_remove,
          includes: config.backtrace_includes,
          ignores: config.backtrace_ignores,
        ),
      )
      expect(sql_after_str_replace[:stack_trace_snippet]).to include("app/models/user.rb:30")
      expect(sql_after_str_replace[:stack_trace_snippet]).not_to include("app/models/book.rb")

      # Same-size Array#[]= and Array#replace on backtrace_ignores
      config.backtrace_remove.replace("/project/")
      config.backtrace_includes = [%r{\A/?(app|lib)/}]
      config.backtrace_ignores = [%r{\A/?lib/}]
      opts_ignores_1 = described_class.backtrace_filter_options(config)
      sql_ignores_1 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_ignores_1[:stack_trace_snippet]).to include("app/models/book.rb:10")
      expect(sql_ignores_1[:stack_trace_snippet]).not_to include("lib/tool.rb")

      config.backtrace_ignores[0] = %r{\A/?app/}
      opts_ignores_2 = described_class.backtrace_filter_options(config)
      expect(opts_ignores_2).not_to equal(opts_ignores_1)
      sql_ignores_2 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_ignores_2[:stack_trace_snippet]).to include("lib/tool.rb:20")
      expect(sql_ignores_2[:stack_trace_snippet]).not_to include("app/models/book.rb")

      config.backtrace_ignores.replace([%r{\A/?lib/}])
      opts_ignores_3 = described_class.backtrace_filter_options(config)
      expect(opts_ignores_3).not_to equal(opts_ignores_2)
      sql_ignores_3 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_ignores_3[:stack_trace_snippet]).to include("app/models/book.rb:10")
      expect(sql_ignores_3[:stack_trace_snippet]).not_to include("lib/tool.rb")

      # Regexp replacement with same size on backtrace_remove
      config.backtrace_remove = %r{\A/project/}
      config.backtrace_ignores = nil
      opts_re_remove_1 = described_class.backtrace_filter_options(config)
      sql_re_remove_1 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_re_remove_1[:stack_trace_snippet]).to include("app/models/book.rb:10")

      config.backtrace_remove = %r{\A/other12/}
      opts_re_remove_2 = described_class.backtrace_filter_options(config)
      expect(opts_re_remove_2).not_to equal(opts_re_remove_1)
      sql_re_remove_2 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_re_remove_2[:stack_trace_snippet]).to include("app/models/user.rb:30")
      expect(sql_re_remove_2[:stack_trace_snippet]).not_to include("app/models/book.rb")

      # Regexp replacement with same source and size, differing in encoding/FIXEDENCODING
      utf8_loc = make_location("/project/app/café.rb", 10)
      allow(Kernel).to receive(:caller_locations).and_return([utf8_loc])
      allow(Kernel).to receive(:caller).and_return([utf8_loc.to_s])
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [/^app/]
      opts_enc_1 = described_class.backtrace_filter_options(config)
      sql_enc_1 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_enc_1[:stack_trace_snippet]).to start_with("app/café.rb:10:")

      config.backtrace_includes[0] = Regexp.new("^app".b, Regexp::FIXEDENCODING)
      opts_enc_2 = described_class.backtrace_filter_options(config)
      expect(opts_enc_2).not_to equal(opts_enc_1)
      sql_enc_2 = described_class.new("SELECT 1", 10, page, nil)
      expect(sql_enc_2[:stack_trace_snippet]).to be_nil
    end

    it "preserves explicit Regexp#timeout when compiling start-anchored path regexes" do
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [
        Regexp.new("^/?(app|lib)/", Regexp::IGNORECASE, timeout: 0.25),
        Regexp.new("^/?config/"),
      ]
      config.backtrace_ignores = [Regexp.new("^/?app/ignored/", 0, timeout: 0.5)]

      opts = described_class.backtrace_filter_options(config)
      expect(opts.path_includes[0].source).to eq('\A/?(app|lib)/')
      expect(opts.path_includes[0].options).to eq(Regexp::IGNORECASE)
      expect(opts.path_includes[0].timeout).to eq(0.25)
      expect(opts.path_includes[1].source).to eq('\A/?config/')
      expect(opts.path_includes[1].timeout).to be_nil
      expect(opts.path_safe_ignores[0].source).to eq('\A/?app/ignored/')
      expect(opts.path_safe_ignores[0].timeout).to eq(0.5)

      # Changing only the Regexp timeout invalidates the cached compiled path regex.
      config.backtrace_includes = [
        Regexp.new("^/?(app|lib)/", Regexp::IGNORECASE, timeout: 1.5),
        Regexp.new("^/?config/"),
      ]
      updated_opts = described_class.backtrace_filter_options(config)
      expect(updated_opts).not_to equal(opts)
      expect(updated_opts.path_includes[0].timeout).to eq(1.5)
    end

    it "keeps the path verdict cache bounded and accurate when exceeding capacity" do
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [%r{\A/?app/}]
      config.backtrace_ignores = nil

      max_size = described_class.const_get(:MAX_PATH_CACHE_SIZE)
      total_paths = max_size + 50
      frames =
        Array.new(total_paths) do |i|
          if i == total_paths - 1
            make_location("/project/app/last_#{i}.rb", 1)
          else
            make_location("/gems/pkg_#{i}/file_#{i}.rb", 1)
          end
        end

      sql = request.add_sql("SELECT 1", 10, page, nil, true)
      sql.add_wait_duration(1, first_fetch: true, backtrace: frames)

      options = described_class.backtrace_filter_options(config)
      expect(options.path_cache.size).to be <= max_size
      expect(sql[:stack_trace_snippet]).to start_with("app/last_#{total_paths - 1}.rb:1:")
    end

    it "handles concurrent filtering requests without raising or corrupting output" do
      config.backtrace_remove = "/project/"
      config.backtrace_includes = [%r{^/?(app|config|lib|test)}]
      config.backtrace_ignores = [%r{^/?app/ignored/}]

      locations = build_sample_locations
      expected =
        reference_filter(
          locations,
          remove: config.backtrace_remove,
          includes: config.backtrace_includes,
          ignores: config.backtrace_ignores,
        )

      threads =
        4.times.map do
          Thread.new do
            50.times do
              local_page = Rack::MiniProfiler::TimerStruct::Page.new({})
              local_req = Rack::MiniProfiler::TimerStruct::Request.createRoot("req", local_page)
              sql = local_req.add_sql("SELECT 1", 10, local_page, nil, true)
              sql.add_wait_duration(1, first_fetch: true, backtrace: locations)
              raise "mismatch" unless sql[:stack_trace_snippet] == expected
            end
          end
        end

      expect { threads.each(&:join) }.not_to raise_error
    end
  end
end
