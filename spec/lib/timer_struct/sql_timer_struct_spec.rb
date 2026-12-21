# frozen_string_literal: true

describe Rack::MiniProfiler::TimerStruct::Sql do
  before do
    allow(Rack::MiniProfiler).to receive(:config).and_return(Rack::MiniProfiler::Config.default)
    @page = Rack::MiniProfiler::TimerStruct::Page.new({})
  end

  describe "valid sql timer" do
    before do
      @sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil, true)
    end

    %i[
      execute_type
      formatted_command_string
      stack_trace_snippet
      start_milliseconds
      duration_milliseconds
      first_fetch_duration_milliseconds
      is_duplicate
      cached
    ].each do |attr_type|
      it "has an #{attr_type}" do
        expect(@sql[attr_type]).not_to be_nil
      end
    end
  end

  it "keeps sub-millisecond start times so fast queries stay in order after the request starts" do
    now = 1000.0004
    clock_travel(now) { @page = Rack::MiniProfiler::TimerStruct::Page.new({}) }
    starts =
      [0.1, 0.3, 0.7].map do |finish|
        clock_travel(now + finish / 1000) do
          described_class.new("SELECT 1", 0.05, @page, nil, nil, true)[:start_milliseconds]
        end
      end

    [0.05, 0.25, 0.65].zip(starts) do |expected, start|
      expect(start).to be_within(0.002).of(expected)
    end
  end

  describe "backtrace" do
    it "has a snippet" do
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil)
      expect(sql[:stack_trace_snippet]).not_to be nil
    end

    it "includes rspec in the trace (default is no filter)" do
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil)
      expect(sql[:stack_trace_snippet]).to match(/rspec/)
    end

    it "doesn't include rspec if we filter for only app" do
      Rack::MiniProfiler.config.backtrace_includes = [%r{/app}]
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil)
      expect(sql[:stack_trace_snippet]).not_to match(/rspec/)
    end

    it "includes rspec if we filter for it" do
      Rack::MiniProfiler.config.backtrace_includes = [%r{/(app|rspec)}]
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil)
      expect(sql[:stack_trace_snippet]).to match(/rspec/)
    end

    it "includes rspec if we filter for it along with something else" do
      Rack::MiniProfiler.config.backtrace_includes = [/rspec/, /something_else/]
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil)
      expect(sql[:stack_trace_snippet]).to match(/rspec/)
    end

    it "ignores rspec if we specifically ignore it" do
      Rack::MiniProfiler.config.backtrace_ignores = [%r{/rspec}]
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil)
      expect(sql[:stack_trace_snippet]).not_to match(/rspec/)
    end

    it "ignores rspec if we specifically ignore it along with something else" do
      Rack::MiniProfiler.config.backtrace_ignores = [%r{/rspec}, /something_else/]
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil)
      expect(sql[:stack_trace_snippet]).not_to match(/rspec/)
    end

    it "omits the backtrace if the query takes less than the threshold time" do
      Rack::MiniProfiler.config.backtrace_threshold_ms = 100
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 50, @page, nil)
      expect(sql[:stack_trace_snippet]).to be nil
    end

    it "skips the backtrace even when the query exceeds the threshold" do
      Rack::MiniProfiler.config.backtrace_threshold_ms = 100
      expect(Kernel).not_to receive(:caller)
      expect(Kernel).not_to receive(:caller_locations)

      sql = described_class.new("SELECT 1", 200, @page, nil, nil, true)

      expect(sql[:stack_trace_snippet]).to be_nil
    end

    it "filters caller_locations by path without stringifying rejected frames for Rails-style includes" do
      Rack::MiniProfiler.config.backtrace_remove = "/project/"
      Rack::MiniProfiler.config.backtrace_includes = [%r{^/?(app|config|lib|test)}]

      gem_loc = eval("caller_locations(0, 1).first", binding, "/gems/activerecord/lib/base.rb", 10)
      app_loc = eval("caller_locations(0, 1).first", binding, "/project/app/models/book.rb", 42)
      allow(gem_loc).to receive(:to_s).and_call_original
      allow(app_loc).to receive(:to_s).and_call_original
      allow(Kernel).to receive(:caller_locations).and_return([gem_loc, app_loc])

      sql = described_class.new("SELECT 1", 200, @page, nil)

      expect(gem_loc).not_to have_received(:to_s)
      expect(app_loc).to have_received(:to_s).once
      expect(sql[:stack_trace_snippet]).to start_with("app/models/book.rb:42:")
    end

    it "skips stringifying path-ignored frames while still honoring method-name and end-anchored ignores" do
      Rack::MiniProfiler.config.backtrace_remove = "/project/"
      Rack::MiniProfiler.config.backtrace_includes = [%r{^/?app/}]
      Rack::MiniProfiler.config.backtrace_ignores = [%r{^/?app/ignored/}, /\bhelper_method\b/]

      ignored_path_loc =
        eval("caller_locations(0, 1).first", binding, "/project/app/ignored/x.rb", 5)
      ignored_method_loc =
        eval(
          "def helper_method; caller_locations(0, 1).first; end; helper_method",
          binding,
          "/project/app/models/book.rb",
          12,
        )
      kept_loc = eval("caller_locations(0, 1).first", binding, "/project/app/models/book.rb", 20)
      allow(ignored_path_loc).to receive(:to_s).and_call_original
      allow(Kernel).to receive(:caller_locations).and_return(
        [ignored_path_loc, ignored_method_loc, kept_loc],
      )

      sql = described_class.new("SELECT 1", 200, @page, nil)

      expect(ignored_path_loc).not_to have_received(:to_s)
      expect(sql[:stack_trace_snippet]).to start_with("app/models/book.rb:20:")
      expect(sql[:stack_trace_snippet]).not_to include("helper_method")
    end

    it "handles non-path-only includes, end-anchored ignores, and repeated backtrace_remove substrings" do
      Rack::MiniProfiler.config.backtrace_remove = "/app"
      Rack::MiniProfiler.config.backtrace_includes = [/^sample\.rb:/, /^nope|special_fn/]
      Rack::MiniProfiler.config.backtrace_ignores = [/\.rb$/]

      allow(Kernel).to receive(:caller).and_return(
        [
          "/app/app/sample.rb:10:in 'load'",
          "/gems/foo.rb:20:in 'special_fn'",
          "/gems/other.rb:30:in 'nope'",
        ],
      )

      sql = described_class.new("SELECT 1", 200, @page, nil)

      # "/app/app/sample.rb:10:in 'load'" -> "/sample.rb:10:in 'load'" (starts with "/", not "sample.rb:")
      # "/gems/foo.rb:20:in 'special_fn'" matches unanchored alternation "special_fn" and does NOT end with ".rb"
      expect(sql[:stack_trace_snippet]).to eq("/gems/foo.rb:20:in 'special_fn'\n")

      Rack::MiniProfiler.config.backtrace_remove = "/project/"
      Rack::MiniProfiler.config.backtrace_includes = [/^sample\.rb:/]
      Rack::MiniProfiler.config.backtrace_ignores = [/\.rb$/]
      allow(Kernel).to receive(:caller).and_return(["/project/sample.rb:10:in 'load'"])

      sql2 = described_class.new("SELECT 1", 200, @page, nil)
      expect(sql2[:stack_trace_snippet]).to eq("sample.rb:10:in 'load'\n")
    end

    it "records a SQL timing when an incompatible filter cannot match a Unicode path" do
      Rack::MiniProfiler.config.backtrace_includes = [/\xE9/n]
      allow(Kernel).to receive(:caller).and_return(["/project/app/café.rb:1"])
      request = Rack::MiniProfiler::TimerStruct::Request.createRoot("request", @page)

      sql = request.add_sql("SELECT 1", 200, @page)

      expect(sql[:stack_trace_snippet]).to be_nil
      expect(sql[:duration_milliseconds]).to eq(200)
      expect(request.sql_timings).to eq([sql])
      expect(@page[:duration_milliseconds_in_sql]).to eq(200)
    end

    it "does not omit the backtrace if the query takes more than the threshold time" do
      Rack::MiniProfiler.config.backtrace_threshold_ms = 100
      sql = Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil)
      expect(sql[:stack_trace_snippet]).not_to be nil
    end
  end

  describe "#add_wait_duration" do
    let(:request) { Rack::MiniProfiler::TimerStruct::Request.createRoot("request", @page) }
    let(:sql) { request.add_sql("SELECT 1", 10, @page, nil, true) }

    it "adds wait time to the existing SQL timing and only includes first-fetch waits in first-fetch time" do
      sql.add_wait_duration(15, first_fetch: true)
      sql.add_wait_duration(20, first_fetch: false)

      expect(sql[:duration_milliseconds]).to eq(45)
      expect(sql[:first_fetch_duration_milliseconds]).to eq(25)
      expect(request[:sql_timings_duration_milliseconds]).to eq(45)
      expect(@page[:duration_milliseconds_in_sql]).to eq(45)
      expect(request.sql_timings).to eq([sql])
      expect(@page[:sql_count]).to eq(1)
    end

    it "still reports reader duration and metadata once, without changing first-fetch time" do
      sql.add_wait_duration(15, first_fetch: true)
      sql.report_reader_duration(5, 2, "User")
      sql.report_reader_duration(5, 3, "Other")

      expect(sql[:duration_milliseconds]).to eq(30)
      expect(sql[:first_fetch_duration_milliseconds]).to eq(25)
      expect(request[:sql_timings_duration_milliseconds]).to eq(30)
      expect(@page[:duration_milliseconds_in_sql]).to eq(30)
      expect(sql[:row_count]).to eq(2)
      expect(sql[:class_name]).to eq("User")
    end

    it "records wait time when an incompatible filter cannot match a Unicode location" do
      location = eval("caller_locations(0, 1).first", binding, "/project/app/café.rb")
      Rack::MiniProfiler.config.backtrace_includes = [/\xE9/n]

      sql.add_wait_duration(15, first_fetch: true, backtrace: [location])

      expect(sql[:stack_trace_snippet]).to be_nil
      expect(sql[:duration_milliseconds]).to eq(25)
      expect(sql[:first_fetch_duration_milliseconds]).to eq(25)
      expect(request[:sql_timings_duration_milliseconds]).to eq(25)
      expect(@page[:duration_milliseconds_in_sql]).to eq(25)
    end

    context "with a backtrace threshold and filters" do
      let(:backtrace) do
        %w[/project/app/users.rb:1 /project/app/ignored.rb:2 /project/spec/users.rb:3]
      end

      before do
        allow(Rack::MiniProfiler.config).to receive_messages(
          backtrace_threshold_ms: 40,
          backtrace_remove: "/project",
          backtrace_includes: [%r{\A/app/}],
          backtrace_ignores: [/ignored/],
        )
      end

      it "stores the filtered backtrace once the total SQL time reaches the threshold" do
        sql.add_wait_duration(20, first_fetch: true, backtrace: backtrace)
        expect(sql[:stack_trace_snippet]).to be_nil

        sql.add_wait_duration(10, first_fetch: false, backtrace: backtrace)
        expect(sql[:stack_trace_snippet]).to eq("/app/users.rb:1\n")

        sql.add_wait_duration(
          10,
          first_fetch: false,
          backtrace: ["other.rb:1"],
          full_backtrace: true,
        )
        expect(sql[:stack_trace_snippet]).to eq("/app/users.rb:1\n")
      end

      it "stringifies a backtrace location only when the threshold is reached" do
        location = caller_locations(0, 1).first
        formatted = "#{location}\n"
        allow(location).to receive(:to_s).and_call_original

        sql.add_wait_duration(20, first_fetch: true, backtrace: [location], full_backtrace: true)
        expect(location).not_to have_received(:to_s)
        expect(sql[:stack_trace_snippet]).to be_nil

        sql.add_wait_duration(10, first_fetch: false, backtrace: [location], full_backtrace: true)
        expect(sql[:stack_trace_snippet]).to eq(formatted)
        expect(location).to have_received(:to_s).once
      end

      it "only uses a supplied backtrace and bypasses filters in full mode" do
        sql.add_wait_duration(20, first_fetch: true, backtrace: backtrace)
        sql.add_wait_duration(10, first_fetch: false)
        expect(sql[:stack_trace_snippet]).to be_nil

        sql.add_wait_duration(5, first_fetch: false, backtrace: backtrace, full_backtrace: true)
        expect(sql[:stack_trace_snippet]).to eq("#{backtrace.join("\n")}\n")
      end

      it "matches full-line semantics for possessive ignore patterns and caret includes with newlines in labels" do
        location = eval("caller_locations(0, 1).first", binding, "/project/app/book.rb", 42)
        allow(Rack::MiniProfiler.config).to receive_messages(
          backtrace_threshold_ms: 0,
          backtrace_remove: "/project/",
          backtrace_includes: nil,
          backtrace_ignores: [%r{\A(?:[^:]+:)*+app/}, /\.rb(?::\d)?+\b/],
        )

        # Neither possessive regex matches the full formatted line "app/book.rb:42:in ..."
        sql_loc = request.add_sql("SELECT 1", 10, @page, nil, true)
        sql_loc.add_wait_duration(1, first_fetch: true, backtrace: [location])
        sql_str = request.add_sql("SELECT 1", 10, @page, nil, true)
        sql_str.add_wait_duration(1, first_fetch: true, backtrace: [location.to_s])
        expect(sql_loc[:stack_trace_snippet]).to eq(sql_str[:stack_trace_snippet])
        expect(sql_loc[:stack_trace_snippet]).to include("app/book.rb:42")

        # Caret include regex must still match after a newline in a method label
        newline_location = caller_locations(0, 1).first
        allow(newline_location).to receive(:path).and_return("/gems/foo.rb")
        allow(newline_location).to receive(:label).and_return("x\napp/dynamic")
        allow(newline_location).to receive(:to_s).and_return("/gems/foo.rb:1:in 'x\napp/dynamic'")
        allow(Rack::MiniProfiler.config).to receive_messages(
          backtrace_threshold_ms: 0,
          backtrace_remove: nil,
          backtrace_includes: [%r{^/?(app|config)}],
          backtrace_ignores: nil,
        )

        sql_nl_loc = request.add_sql("SELECT 1", 10, @page, nil, true)
        sql_nl_loc.add_wait_duration(1, first_fetch: true, backtrace: [newline_location])
        sql_nl_str = request.add_sql("SELECT 1", 10, @page, nil, true)
        sql_nl_str.add_wait_duration(1, first_fetch: true, backtrace: [newline_location.to_s])
        expect(sql_nl_loc[:stack_trace_snippet]).to eq(sql_nl_str[:stack_trace_snippet])
        expect(sql_nl_loc[:stack_trace_snippet]).to include("app/dynamic")
      end
    end
  end

  describe "#params" do
    let(:sample_params) { [%w[name admin], ["value", "string with more than 20"], ["limit", 1]] }

    #def initialize(query, duration_ms, page, parent, params = nil, skip_backtrace = false, full_backtrace = false)
    it "skips parameters by default" do
      Rack::MiniProfiler.config.max_sql_param_length = 0
      sql = sql_with_params(sample_params)
      expect(sql[:parameters]).to be nil
    end

    it "stores parameters untouched" do
      Rack::MiniProfiler.config.max_sql_param_length = nil
      sql = sql_with_params(sample_params)
      expect(sql[:parameters]).to eq sample_params
    end

    it "truncates string parameters" do
      Rack::MiniProfiler.config.max_sql_param_length = 6
      sql = sql_with_params(sample_params)
      expect(sql[:parameters]).to eq [%w[name admin], %w[value string...], ["limit", 1]]
    end

    def sql_with_params(params)
      Rack::MiniProfiler::TimerStruct::Sql.new("SELECT * FROM users", 200, @page, nil, params)
    end
  end

  describe "#formatted_command_string" do
    it "escapes malicious code" do
      malicious_query = <<-SQL
        UPDATE "table" SET "column" = '<iframe srcdoc="<script>alert(&#x22;hi&#x22;)</script>" />'
      SQL
      escaped_query = <<-SQL
        UPDATE &quot;table&quot; SET &quot;column&quot; = &#39;&lt;iframe srcdoc=&quot;&lt;script&gt;alert(&amp;#x22;hi&amp;#x22;)&lt;/script&gt;&quot; /&gt;&#39;
      SQL
      sql = Rack::MiniProfiler::TimerStruct::Sql.new(malicious_query, 200, @page, nil, {})
      expect(sql[:formatted_command_string]).to eq(escaped_query)
    end
  end

  describe "#update_query" do
    it "replaces the query with escaped SQL" do
      sql = described_class.new("statement_name", 10, @page, nil, nil, true)
      sql.update_query("SELECT '<tag>&'")
      expect(sql[:formatted_command_string]).to eq("SELECT &#39;&lt;tag&gt;&amp;&#39;")
    end

    it "keeps a redacted query hidden" do
      sql = described_class.new(nil, 10, @page, nil, nil, true)
      sql.update_query("SELECT 1")
      expect(sql[:formatted_command_string]).to be_nil
    end
  end
end
