# frozen_string_literal: true

require "active_support/json"

describe Rack::MiniProfiler::TimerStruct::Page do
  before { @page = Rack::MiniProfiler::TimerStruct::Page.new({}) }

  it "has an Id" do
    expect(@page[:id]).not_to be_nil
  end

  it "has a Root" do
    expect(@page[:root]).not_to be_nil
  end

  describe "to_json" do
    before do
      @json = @page.to_json
      @deserialized = ::JSON.parse(@json)
    end

    it "has a Started element" do
      expect(@deserialized["started_formatted"]).not_to be_nil
      expect(@deserialized["started_formatted"]).to match(/Date\(\d{13}\)/)
    end

    it "has a DurationMilliseconds element" do
      expect(@deserialized["duration_milliseconds"]).not_to be_nil
    end
  end

  it "scrubs request strings with mixed or invalid encodings" do
    page =
      described_class.new(
        "REQUEST_METHOD" => "GET",
        "SERVER_NAME" => "host\xFF".b,
        "SERVER_PORT" => "30\xFF".b,
        "SCRIPT_NAME" => "/café",
        "PATH_INFO" => "/bad\xFF".b,
        "QUERY_STRING" => "q=\xFF".b,
      )
    expect(page[:request_path]).to eq("/bad�")
    expect(page[:name]).to eq("/bad�?q=�")
    expect(page.root[:name]).to eq("GET http://host�:30�/café/bad�?q=�")
  end

  it "falls back to scrubbed JSON when app-supplied strings are invalid" do
    @page[:custom_fields] = { "agent" => "bot\xFF".b }
    @page.root.add_child("step\xFF".b)
    json = JSON.parse(@page.to_json)
    expect(json["custom_fields"]).to eq("agent" => "bot�")
    expect(json["root"]["children"][0]["name"]).to eq("step�")
  end

  describe ".from_hash" do
    it "can re-create Page struct from hash object" do
      page =
        described_class.new(
          { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/some/path", "SERVER_NAME" => "server001" },
        )
      page[:custom_fields] = { "field1" => "value1", "field2" => "value2" }
      page[:root].add_custom("redis", 1, page)

      from_json_page = described_class.from_hash(JSON.parse(page.to_json))
      expect(from_json_page[:custom_fields]).to eq(page[:custom_fields])
      expect(from_json_page.to_json).to eq(page.to_json)
    end

    it "does not mutate caller-owned hashes or arrays" do
      page = described_class.new("REQUEST_METHOD" => "GET", "PATH_INFO" => "/books")
      child = page.root.add_child("child")
      child.add_sql("SELECT 1", 1.5, page, nil, true)
      child.add_custom("redis", 0.5, page)
      page.root.record_time(5.0)

      input = JSON.parse(page.to_storage_json)
      snapshot = Marshal.load(Marshal.dump(input))

      described_class.from_hash(input)
      expect(input).to eq(snapshot)
    end
  end

  describe "storage JSON" do
    it "round-trips and renders a live page with more than 100 nested timing steps" do
      step = @page.root
      150.times { |index| step = step.add_child("step #{index}") }

      live_rendered = JSON.parse(@page.to_json, max_nesting: described_class::STORAGE_MAX_NESTING)
      live_last =
        150
          .times
          .reduce(live_rendered.fetch("root")) { |parent, _| parent.fetch("children").fetch(0) }
      expect(live_last["name"]).to eq("step 149")

      loaded = described_class.from_storage_json(@page.to_storage_json)
      rendered = JSON.parse(loaded.to_json, max_nesting: described_class::STORAGE_MAX_NESTING)
      last_step =
        150.times.reduce(rendered.fetch("root")) { |parent, _| parent.fetch("children").fetch(0) }
      expect(last_step["name"]).to eq("step 149")
    end

    it "delegates TimerStruct::Base#to_json with JSON::State while preserving standalone calls" do
      sql = @page.root.add_sql("SELECT 1", 1.5, @page, nil, true)
      expect(JSON.parse(sql.to_json)["formatted_command_string"]).to eq("SELECT 1")

      state = ::JSON::State.new(max_nesting: described_class::STORAGE_MAX_NESTING)
      expect(JSON.parse(sql.to_json(state))["formatted_command_string"]).to eq("SELECT 1")
    end

    it "uses the direct JSON fast path for clean pages and falls back on cycles or invalid bytes" do
      @page[:request_path] = "/books"
      @page[:custom_fields] = { "version" => "1.0", "count" => 2 }
      @page.root.add_sql("SELECT 1", 1.5, @page, nil, true)
      @page.root.record_time(12.5)

      expect(@page).not_to receive(:storage_value)
      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded[:custom_fields]).to eq("version" => "1.0", "count" => 2)
      expect(loaded.duration_ms).to eq(12.5)
      expect(loaded.root[:sql_timings].first[:formatted_command_string]).to eq("SELECT 1")
    end

    it "falls back cleanly when the timing tree contains a cycle or invalid SQL bytes with empty custom fields" do
      @page.root.add_sql("SELECT \xFF".b, 1.5, @page, nil, true)
      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded.root[:sql_timings].first[:formatted_command_string]).to eq("SELECT \uFFFD")

      cyclic_page = described_class.new("PATH_INFO" => "/cycle")
      child = cyclic_page.root.add_child("loop")
      child[:children] << child
      loaded_cyclic = described_class.from_storage_json(cyclic_page.to_storage_json)
      expect(loaded_cyclic.root[:children].first[:children]).to eq([nil])
    end

    it "stores Rational durations on child steps as JSON numbers" do
      child = @page.root.add_child("child")
      child.record_time(Rational(3, 2))
      @page.root.record_time(5)

      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded.root[:children].first[:duration_milliseconds]).to eq(1.5)
      expect(loaded.root[:duration_without_children_milliseconds]).to eq(3.5)
    end

    it "preserves dynamic string keys on non-flamegraph pages including nested SQL bind hashes" do
      allow(Rack::MiniProfiler.config).to receive(:max_sql_param_length).and_return(nil)
      child = @page.root.add_child("child")
      child.add_sql("SELECT 1", 1.5, @page, [["payload", { "nested_key" => 1 }]], true)
      child.add_custom("redis", 0.5, @page)
      @page[:custom_fields] = { "field1" => "value1", "nested" => { "field2" => "value2" } }
      @page[:random] = { "arbitrary key" => true }
      @page[:client_timings] = Rack::MiniProfiler::TimerStruct::Client.new(
        redirect_count: 1,
        timings: [{ "Name" => "Load", "Start" => 1, "Duration" => 2 }],
      )
      @page.root.record_time(10)

      loaded = described_class.from_storage_json(@page.to_storage_json)
      loaded_child = loaded.root[:children].first
      expect(loaded_child[:sql_timings].first[:parameters]).to eq(
        [["payload", { "nested_key" => 1 }]],
      )
      expect(loaded_child[:custom_timings].keys).to eq(["redis"])
      expect(loaded_child[:custom_timings]["redis"].first[:type]).to eq("redis")
      expect(loaded_child[:custom_timing_stats]).to eq("redis" => { count: 1, duration: 0.5 })
      expect(loaded[:custom_timing_stats]).to eq(
        "redis" => {
          count: 1,
          duration: 0.5,
          round_trips: 1,
        },
      )
      expect(loaded[:custom_fields]).to eq(
        "field1" => "value1",
        "nested" => {
          "field2" => "value2",
        },
      )
      expect(loaded[:random]).to eq("arbitrary key" => true)
      expect(loaded[:client_timings]).to eq(
        redirect_count: 1,
        timings: [{ "Name" => "Load", "Start" => 1, "Duration" => 2 }],
      )
    end

    it "replaces ancestor cycles with null without discarding shared values" do
      fields = {}
      list = [fields]
      list << list
      shared = { "number" => 1 }
      fields.merge!("self" => fields, "list" => list, "shared" => shared, "repeated" => shared)
      @page[:custom_fields] = fields

      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded[:custom_fields]).to eq(
        "self" => nil,
        "list" => [nil, nil],
        "shared" => shared,
        "repeated" => shared,
      )
      expect(fields["self"]).to equal(fields)
    end

    it "stores Rational durations as JSON numbers" do
      @page.root.record_time(Rational(3, 2))
      loaded = described_class.from_storage_json(@page.to_storage_json)

      expect(loaded.duration_ms).to be_a(Float)
      expect(loaded.duration_ms.round(1)).to eq(1.5)
      expect(JSON.parse(loaded.to_json)["duration_milliseconds"]).to eq(1.5)
    end

    it "stores missing and non-finite root durations as zero" do
      [nil, Float::NAN, Float::INFINITY, -Float::INFINITY].each do |duration|
        @page.root[:duration_milliseconds] = duration
        loaded = described_class.from_storage_json(@page.to_storage_json)

        expect(loaded.duration_ms.round(1)).to eq(0)
        expect([1, loaded.duration_ms].sort).to eq([0, 1])
      end
    end

    it "restores structure without changing dynamic keys" do
      child = @page.root.add_child("child")
      grandchild = child.add_child("grandchild")
      sql = grandchild.add_sql("SELECT 1", 1.5, @page, nil, true)
      custom = grandchild.add_custom("PostgreSQL pipeline wait", 2, @page)
      stats = { "PostgreSQL pipeline wait" => { count: 1, duration: 2.0 } }
      @page.root.record_time(10)
      @page[:random] = { "arbitrary key" => true }
      @page[:custom_fields] = { "field1" => "value1", "nested" => { "field2" => "value2" } }
      @page[:client_timings] = Rack::MiniProfiler::TimerStruct::Client.new(
        redirect_count: 1,
        timings: [{ "Name" => "Load", "Start" => 1, "Duration" => 2 }],
      )
      @page[:flamegraph] = { frames: { 123 => { name: "frame" } } }
      @page[:has_flamegraph] = true

      loaded = described_class.from_storage_json(@page.to_storage_json)
      loaded_child = loaded.root[:children].first
      loaded_grandchild = loaded_child[:children].first
      expect(loaded_child[:name]).to eq("child")
      expect(loaded_grandchild[:name]).to eq("grandchild")
      expect(loaded_grandchild[:sql_timings]).to eq([sql.attributes])
      expect(loaded_grandchild[:custom_timings]).to eq(
        "PostgreSQL pipeline wait" => [custom.attributes],
      )
      expect(loaded_grandchild[:custom_timing_stats]).to eq(stats)
      expect(loaded[:custom_timing_stats]).to eq(stats)
      expect(loaded[:id]).to eq(@page[:id])
      expect(loaded.duration_ms).to eq(10)
      expect(loaded[:random]).to eq(@page[:random])
      expect(loaded[:custom_fields]).to eq(@page[:custom_fields])
      expect(loaded[:client_timings]).to eq(@page[:client_timings].attributes)
      expect(loaded[:flamegraph]).to eq("frames" => { "123" => { "name" => "frame" } })
      expect(JSON.parse(loaded.to_json)).not_to have_key("flamegraph")
    end

    it "can re-save a loaded page after attaching new client timings" do
      @page[:flamegraph] = { "samples" => 3 }
      @page[:has_memory_report] = true
      @page[:memory_report] = "Total allocated: 123 bytes\nsecret_token=abc\n"
      loaded = described_class.from_storage_json(@page.to_storage_json)
      loaded[:client_timings] = Rack::MiniProfiler::TimerStruct::Client.new(
        redirect_count: 0,
        timings: [],
      )
      loaded[:has_user_viewed] = true

      reloaded = described_class.from_storage_json(loaded.to_storage_json)
      expect(reloaded[:client_timings]).to eq(redirect_count: 0, timings: [])
      expect(reloaded[:has_user_viewed]).to eq(true)
      expect(reloaded[:flamegraph]).to eq(@page[:flamegraph])
      expect(reloaded[:has_memory_report]).to eq(true)
      expect(reloaded[:memory_report]).to eq(@page[:memory_report])
      expect(reloaded.root).to eq(loaded.root)
      expect(JSON.parse(reloaded.to_json)).not_to have_key("memory_report")
      expect(JSON.parse(reloaded.to_browser_json)).not_to have_key("memory_report")
      expect(reloaded.as_json).not_to have_key("memory_report")
    end

    it "scrubs invalid strings and converts non-finite floats to null without modifying the live page" do
      allow(Rack::MiniProfiler.config).to receive(:max_sql_param_length).and_return(nil)
      sql = @page.root.add_sql("SELECT \xFF".b, 1.5, @page, [["bind", "value\xFF"]], true)
      @page[:custom_fields] = { "bad\xFF" => [Float::NAN, Float::INFINITY, -Float::INFINITY, 2.5] }
      @page[:random] = "caf\xE9".b.force_encoding(Encoding::ISO_8859_1)

      loaded = described_class.from_storage_json(@page.to_storage_json)
      loaded_sql = loaded.root[:sql_timings].first
      expect(loaded_sql[:formatted_command_string]).to eq("SELECT �")
      expect(loaded_sql[:parameters]).to eq([%w[bind value�]])
      expect(loaded[:custom_fields]).to eq("bad�" => [nil, nil, nil, 2.5])
      expect(loaded[:random]).to eq("café")
      expect(sql[:formatted_command_string]).to eq("SELECT \xFF".b)
      expect(@page[:custom_fields].values.first.first).to be_nan
    end

    it "returns nil for missing, corrupt, or non-page input" do
      [nil, 123, {}, "{", '{"key":"' + "\xFF" + '"}', "null", "[]", '"string"', "{}"].each do |raw|
        expect(described_class.from_storage_json(raw)).to be_nil
      end

      payload = JSON.parse(@page.to_storage_json)
      [nil, "not a number"].each do |duration|
        payload["root"]["duration_milliseconds"] = duration
        expect(described_class.from_storage_json(JSON.generate(payload))).to be_nil
      end
    end

    it "requires a string path to serve a stored flamegraph" do
      @page[:flamegraph] = { "samples" => 3 }
      payload = JSON.parse(@page.to_storage_json)
      expect(described_class.from_storage_json(JSON.generate(payload))[:request_path]).to eq("")
      expect(@page[:request_path]).to be_nil

      [nil, 42].each do |path|
        payload["request_path"] = path
        expect(described_class.from_storage_json(JSON.generate(payload))).to be_nil
      end

      payload["flamegraph"] = nil
      expect(described_class.from_storage_json(JSON.generate(payload))).to be_nil
    end

    it "sanitizes nested Rationals even when root duration is a float" do
      child = @page.root.add_child("child")
      child.record_time(Rational(3, 2))
      @page.root.record_time(5.0)
      expect(@page.send(:fast_storage_json?)).to be(false)

      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded.root[:children].first[:duration_milliseconds]).to eq(1.5)
      expect(loaded.root[:children].first[:duration_milliseconds]).to be_a(Float)
    end

    it "sanitizes custom serializers inside SQL binds without invoking their to_json" do
      custom_val =
        Object.new.tap do |o|
          def o.to_s
            "safe-string"
          end

          def o.to_json(*)
            '{"leaked":true}'
          end
        end
      allow(Rack::MiniProfiler.config).to receive(:max_sql_param_length).and_return(nil)
      @page.root.record_time(5.0)
      @page.root.add_sql("SELECT 1", 1.0, @page, [["param", custom_val]], true)
      expect(@page.send(:fast_storage_json?)).to be(false)

      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded.root[:sql_timings].first[:parameters]).to eq([%w[param safe-string]])
    end

    it "preserves canonical :user ownership over conflicting string keys and String subclasses" do
      @page.root.record_time(5.0)
      [
        [nil, nil],
        %w[alice alice],
        [42, 42],
        [:admin, "admin"],
      ].each do |canonical_user, expected_user|
        @page[:user] = canonical_user
        @page["user"] = "spoofed-owner"
        expect(@page.send(:fast_storage_json?)).to be(false)
        loaded = described_class.from_storage_json(@page.to_storage_json)
        expect(loaded[:user]).to eq(expected_user)
      end

      evil_string_class =
        Class.new(String) do
          def to_json(*)
            '"hijacked"'
          end
        end
      @page.attributes.delete("user")
      @page[:user] = evil_string_class.new("real-owner")
      expect(@page.send(:fast_storage_json?)).to be(false)
      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded[:user]).to eq("real-owner")
    end

    it "falls back to storage_value for custom TimerStruct::Base subclasses" do
      custom_timer =
        Class
          .new(Rack::MiniProfiler::TimerStruct::Base) do
            def to_json(*)
              '{"unexpected":true}'
            end
          end
          .new(expected: true)
      @page.root.record_time(5.0)
      @page[:additional_data] = custom_timer
      expect(@page.send(:fast_storage_json?)).to be(false)

      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded[:additional_data]).to eq("expected" => true)
    end

    it "handles direct page cycles and nested pages without leaking excluded fields" do
      @page.root.record_time(5.0)
      @page[:additional_data] = @page
      @page[:memory_report] = "private diagnostic data"
      @page[:flamegraph] = { "samples" => 1 }
      expect(@page.send(:fast_storage_json?)).to be(false)

      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded[:additional_data]).to be_nil
      expect(JSON.parse(@page.to_json)["additional_data"]).to be_nil
      expect(JSON.parse(JSON.generate(@page))["additional_data"]).to be_nil

      @page[:name] = Float::NAN
      generated = JSON.generate(@page)
      parsed = JSON.parse(generated)
      expect(parsed["additional_data"]).to be_nil
      expect(parsed).not_to have_key("memory_report")
      expect(parsed).not_to have_key("flamegraph")
      expect(generated).not_to include("private diagnostic data")

      inner = described_class.new({})
      inner[:memory_report] = "nested private diagnostic data"
      inner[:flamegraph] = { "samples" => 99 }
      outer = described_class.new({})
      outer[:additional_data] = inner
      outer[:name] = Float::NAN

      nested_json = JSON.generate(outer)
      nested_parsed = JSON.parse(nested_json)
      expect(nested_parsed["additional_data"]).not_to have_key("memory_report")
      expect(nested_parsed["additional_data"]).not_to have_key("flamegraph")
      expect(nested_json).not_to include("nested private diagnostic data")

      outer[:name] = "/outer"
      outer[:memory_report] = "outer private report"
      reloaded_outer = described_class.from_storage_json(outer.to_storage_json)
      expect(reloaded_outer[:memory_report]).to eq("outer private report")
      browser_json = reloaded_outer.to_browser_json
      browser_parsed = JSON.parse(browser_json)
      expect(browser_parsed["additional_data"]).not_to have_key("memory_report")
      expect(browser_parsed["additional_data"]).not_to have_key("flamegraph")
      expect(browser_json).not_to include("nested private diagnostic data")
    end

    it "takes the storage fast path for SQL queries even when ERB::Util.html_escape returns ActiveSupport::SafeBuffer" do
      require "active_support/core_ext/string/output_safety"
      @page[:user] = "real-owner"
      @page.root.record_time(5.0)
      allow(ERB::Util).to receive(:html_escape).and_wrap_original do |m, s|
        ActiveSupport::SafeBuffer.new(m.call(s))
      end

      sql = @page.root.add_sql('SELECT "users".* FROM "users"', 1.0, @page, nil, true)
      expect(sql[:formatted_command_string]).to be_instance_of(String)
      expect(@page.send(:fast_storage_json?)).to be(true)
      loaded = described_class.from_storage_json(@page.to_storage_json)
      expect(loaded.root[:sql_timings].first[:formatted_command_string]).to eq(
        "SELECT &quot;users&quot;.* FROM &quot;users&quot;",
      )
    end

    it "restores whitespace-formatted JSON without symbolizing dynamic parameter or custom keys" do
      allow(Rack::MiniProfiler.config).to receive(:max_sql_param_length).and_return(nil)
      @page.root.add_sql("SELECT 1", 1.0, @page, [["payload", { "nested_key" => 1 }]], true)
      @page[:custom_fields] = { "dynamic_key" => { "inner" => 2 } }
      @page.root.record_time(5.0)

      pretty_json = JSON.pretty_generate(JSON.parse(@page.to_storage_json))
      loaded = described_class.from_storage_json(pretty_json)
      expect(loaded.root[:sql_timings].first[:parameters]).to eq(
        [["payload", { "nested_key" => 1 }]],
      )
      expect(loaded[:custom_fields]).to eq("dynamic_key" => { "inner" => 2 })
    end
  end

  describe ".to_json" do
    it "does not include the flamegraph itself" do
      page =
        described_class.new(
          { "REQUEST_METHOD" => "POST", "PATH_INFO" => "/some/path", "SERVER_NAME" => "server001" },
        )
      page[:has_flamegraph] = true
      page[:flamegraph] = { fake: "data" }
      result = JSON.parse(page.to_json)
      expect(result["flamegraph"]).to eq(nil)
      expect(result["has_flamegraph"]).to eq(true)
    end

    it "publishes only the presence of a saved memory report" do
      expect(JSON.parse(@page.to_json)).not_to have_key("has_memory_report")
      @page[:has_memory_report] = true
      @page[:memory_report] = "private allocation data"
      [JSON.parse(@page.to_json), JSON.parse(@page.to_browser_json), @page.as_json].each do |result|
        expect(result).not_to have_key("memory_report")
        expect(result["has_memory_report"]).to be(true)
      end
      expect(@page.as_json(only: %i[id memory_report])).not_to have_key("memory_report")
    end
  end
end
