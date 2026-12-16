# frozen_string_literal: true

require "bigdecimal"

describe "Rack::MiniProfiler::TimerStruct::Page storage JSON equivalence" do
  # Reference copy of the pre-optimization fast_storage_json?, to_storage_json,
  # and from_storage_json algorithms to verify exact output & structure parity.
  module LegacyStorageReference
    STORAGE_MAX_NESTING = Rack::MiniProfiler::TimerStruct::Page::STORAGE_MAX_NESTING

    module_function

    def to_storage_json(page)
      if fast_storage_json?(page)
        begin
          return ::JSON.generate(page.attributes, max_nesting: STORAGE_MAX_NESTING)
        rescue ::JSON::JSONError, EncodingError
          # fall back
        end
      end

      ancestors = {}.compare_by_identity
      ancestors[page] = true
      attrs = page.send(:storage_value, page.attributes, ancestors)
      root = attrs["root"]
      root["duration_milliseconds"] = 0 unless Numeric === root["duration_milliseconds"]
      attrs["request_path"] = "" if attrs["flamegraph"] && attrs["request_path"].nil?
      user = page[:user]
      attrs["user"] = if Rack::MiniProfiler::TimerStruct::Page.owner(user)
        page.send(:storage_value, user, {}.compare_by_identity)
      end
      ::JSON.generate(attrs, max_nesting: STORAGE_MAX_NESTING)
    end

    def fast_storage_json?(page)
      attrs = page.attributes
      return false unless attrs.instance_of?(Hash)

      user = attrs[:user]
      unless user.nil?
        return false unless user.instance_of?(String) || Integer === user || Symbol === user
        return false unless Rack::MiniProfiler::TimerStruct::Page.owner(user)
      end
      return false unless attrs.key?(:user)
      return false if attrs[:flamegraph] && attrs[:request_path].nil?

      root = attrs[:root]
      return false unless trusted_timer_struct?(root) || root.instance_of?(Hash)
      return false unless finite_storage_number?(root[:duration_milliseconds])

      fast_storage_hash?(attrs, 0, symbols_only: true)
    end

    def trusted_timer_struct?(value)
      value.instance_of?(Rack::MiniProfiler::TimerStruct::Request) ||
        value.instance_of?(Rack::MiniProfiler::TimerStruct::Sql) ||
        value.instance_of?(Rack::MiniProfiler::TimerStruct::Custom) ||
        value.instance_of?(Rack::MiniProfiler::TimerStruct::Client)
    end

    def finite_storage_number?(value)
      Integer === value || (Float === value && value.finite?)
    end

    def fast_storage_value?(value, depth)
      return false if depth > STORAGE_MAX_NESTING

      case value
      when Integer, TrueClass, FalseClass, NilClass
        true
      when Float
        value.finite?
      when String
        utf8_storage_string?(value)
      when Symbol
        utf8_storage_symbol?(value)
      when Rack::MiniProfiler::TimerStruct::Base
        return false unless trusted_timer_struct?(value)
        fast_storage_hash?(value.attributes, depth + 1, symbols_only: true)
      when Hash
        return false unless value.instance_of?(Hash)
        fast_storage_hash?(value, depth + 1)
      when Array
        return false unless value.instance_of?(Array)
        fast_storage_array?(value, depth + 1)
      else
        false
      end
    end

    def fast_storage_hash?(hash, depth, symbols_only: false)
      return false unless hash.instance_of?(Hash)
      return true if hash.empty?

      next_depth = depth + 1
      return false if next_depth > STORAGE_MAX_NESTING

      key_kind = nil
      hash.each do |key, value|
        if Symbol === key
          return false unless utf8_storage_symbol?(key)
          kind = :sym
        elsif symbols_only
          return false
        elsif key.instance_of?(String)
          return false unless utf8_storage_string?(key)
          kind = :str
        elsif Integer === key
          kind = :int
        else
          return false
        end

        if key_kind.nil?
          key_kind = kind
        elsif key_kind != kind
          return false
        end

        return false unless fast_storage_value?(value, next_depth)
      end
      true
    end

    def fast_storage_array?(array, depth)
      return true if array.empty?

      next_depth = depth + 1
      return false if next_depth > STORAGE_MAX_NESTING
      return true if Integer === array[0] && array.all?(Integer)

      array.each { |item| return false unless fast_storage_value?(item, next_depth) }
      true
    end

    def utf8_storage_string?(value)
      value.instance_of?(String) && (value.encoding == Encoding::UTF_8 || value.ascii_only?) &&
        value.valid_encoding?
    end

    def utf8_storage_symbol?(value)
      name = value.name
      (name.encoding == Encoding::UTF_8 || name.ascii_only?) && name.valid_encoding?
    end

    def from_storage_json(raw)
      return unless String === raw

      raw = raw.dup.force_encoding(Encoding::UTF_8) unless raw.encoding == Encoding::UTF_8
      return unless raw.valid_encoding?

      hash = ::JSON.parse(raw, max_nesting: STORAGE_MAX_NESTING)
      return unless storage_page?(hash)

      page = Rack::MiniProfiler::TimerStruct::Page.allocate
      page.instance_variable_set(:@attributes, restore_attributes!(hash))
      page
    rescue ::JSON::ParserError, EncodingError
      nil
    end

    def storage_page?(hash)
      unless Hash === hash && String === hash["id"] && Integer === hash["started_at"] &&
               Hash === hash["custom_timing_stats"] && Hash === hash["root"]
        return false
      end

      path = hash["request_path"]
      return false unless path.nil? || String === path
      return false if path.nil? && hash["flamegraph"]

      duration = hash["root"]["duration_milliseconds"]
      Integer === duration || (Float === duration && duration.finite?)
    end

    def restore_attributes!(hash)
      attrs = symbolize_keys(hash)
      attrs[:root] = restore_request!(attrs[:root]) if Hash === attrs[:root]
      attrs[:client_timings] = symbolize_keys(attrs[:client_timings]) if Hash ===
        attrs[:client_timings]
      restore_timing_stats!(attrs)
      attrs
    end

    def restore_request!(hash)
      return hash unless Hash === hash

      request = symbolize_keys(hash)
      request[:children].map! { |child| restore_request!(child) } if Array === request[:children]
      if Array === request[:sql_timings]
        request[:sql_timings].map! { |timing| symbolize_keys(timing) }
      end
      if Hash === request[:custom_timings] && !request[:custom_timings].empty?
        request[:custom_timings].each_value do |timings|
          timings.map! { |timing| symbolize_keys(timing) } if Array === timings
        end
      end
      restore_timing_stats!(request)
      request
    end

    def restore_timing_stats!(attrs)
      if Hash === attrs[:custom_timing_stats] && !attrs[:custom_timing_stats].empty?
        attrs[:custom_timing_stats].transform_values! { |stats| symbolize_keys(stats) }
      end
    end

    def symbolize_keys(hash)
      return hash unless Hash === hash

      hash.transform_keys { |key| String === key ? key.to_sym : key }
    end
  end

  def assert_deep_key_type_equality(actual, expected, path = "$")
    expect(actual.class).to eq(expected.class), "class mismatch at #{path}"
    case expected
    when Hash
      expect(actual.keys).to eq(expected.keys), "keys mismatch at #{path}"
      actual
        .keys
        .zip(expected.keys)
        .each do |ak, ek|
          expect(ak.class).to eq(ek.class), "key class mismatch at #{path}[#{ek.inspect}]"
        end
      expected.each { |k, v| assert_deep_key_type_equality(actual[k], v, "#{path}[#{k.inspect}]") }
    when Array
      expect(actual.length).to eq(expected.length), "array length mismatch at #{path}"
      expected.each_with_index do |item, idx|
        assert_deep_key_type_equality(actual[idx], item, "#{path}[#{idx}]")
      end
    else
      expect(actual).to eq(expected), "value mismatch at #{path}"
    end
  end

  def assert_storage_equivalence(page)
    expected_fast = LegacyStorageReference.fast_storage_json?(page)
    actual_fast = page.send(:fast_storage_json?)
    expect(actual_fast).to eq(expected_fast)

    expected_json = LegacyStorageReference.to_storage_json(page)
    actual_json = page.to_storage_json
    expect(actual_json).to eq(expected_json)

    expected_loaded = LegacyStorageReference.from_storage_json(expected_json)
    actual_loaded = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(actual_json)
    if expected_loaded.nil?
      expect(actual_loaded).to be_nil
    else
      assert_deep_key_type_equality(actual_loaded.attributes, expected_loaded.attributes)
      # Re-saving a restored page must also match legacy output identically.
      expect(actual_loaded.send(:fast_storage_json?)).to eq(
        LegacyStorageReference.fast_storage_json?(expected_loaded),
      )
      expect(actual_loaded.to_storage_json).to eq(
        LegacyStorageReference.to_storage_json(expected_loaded),
      )
    end
  end

  def build_standard_page
    page =
      Rack::MiniProfiler::TimerStruct::Page.new(
        "REQUEST_METHOD" => "GET",
        "PATH_INFO" => "/books",
        "QUERY_STRING" => "page=1",
        "SERVER_NAME" => "localhost",
        "SERVER_PORT" => "3000",
        "SCRIPT_NAME" => "",
      )
    page[:user] = "alice"
    page[:custom_fields] = { "controller" => "Books", "nested" => { "tier" => "web" } }
    page[:client_timings] = Rack::MiniProfiler::TimerStruct::Client.new(
      redirect_count: 1,
      timings: [{ "Name" => "Load", "Start" => 1, "Duration" => 2 }],
    )
    child = page.root.add_child("render")
    sql = child.add_sql("SELECT * FROM books WHERE id = $1", 1.25, page, [["id", 42]], true)
    sql[:stack_trace_snippet] = "app/models/book.rb:12:in `find'\n"
    child.add_custom("redis", 0.5, page)
    child.add_custom("redis", 0.8, page, commands: 4)
    child.record_time(5.5)
    page.root.record_time(12.5)
    page
  end

  it "matches legacy output identically on rich live and restored pages" do
    page = build_standard_page
    expect(page.send(:fast_storage_json?)).to be(true)
    assert_storage_equivalence(page)
  end

  it "matches legacy output across invalid encodings and non-UTF-8 strings/symbols" do
    allow(Rack::MiniProfiler.config).to receive(:max_sql_param_length).and_return(nil)

    mutators = [
      ->(p) do
        p.root[:children].first[:sql_timings].first[:formatted_command_string] = "bad\xFF".b
      end,
      ->(p) { p.root[:children].first[:sql_timings].first[:stack_trace_snippet] = "bad\xFF" },
      ->(p) { p.root[:children].first[:sql_timings].first[:class_name] = "caf\xE9".b },
      ->(p) { p.root[:children].first[:sql_timings].first[:parameters] = [["k\xFF".b, "v"]] },
      ->(p) { p.root[:children].first[:sql_timings].first[:parameters] = [["k", "v\xFF"]] },
      ->(p) { p.root[:children].first[:sql_timings].first[:parameters] = [["k", "ok".b]] },
      ->(p) { p.root[:children].first[:name] = "caf\xE9".b.force_encoding(Encoding::ISO_8859_1) },
      ->(p) do
        p[:custom_fields] = { "café" => 1, "caf\xE9".b.force_encoding(Encoding::ISO_8859_1) => 2 }
      end,
      ->(p) { p[:custom_fields] = { "bad\xFF".b => "value" } },
      ->(p) { p[:extra_sym] = "caf\xE9".b.to_sym },
      ->(p) { p["caf\xE9".b.to_sym] = "value" },
      ->(p) { p[:extra_iso_sym] = "caf\xE9".b.force_encoding(Encoding::ISO_8859_1).to_sym },
      ->(p) { p.root[:children].first[:custom_timings]["redis"].first[:type] = "r\xFF".b },
    ]

    mutators.each do |mutate|
      page = build_standard_page
      mutate.call(page)
      assert_storage_equivalence(page)
    end
  end

  it "matches legacy output across non-finite floats, Rational, and BigDecimal" do
    allow(Rack::MiniProfiler.config).to receive(:max_sql_param_length).and_return(nil)

    mutators = [
      ->(p) { p.root[:duration_milliseconds] = Float::NAN },
      ->(p) { p.root[:duration_milliseconds] = Float::INFINITY },
      ->(p) { p.root[:duration_milliseconds] = -Float::INFINITY },
      ->(p) { p.root[:duration_milliseconds] = Rational(3, 2) },
      ->(p) { p.root[:duration_milliseconds] = BigDecimal("4.25") },
      ->(p) { p.root[:duration_milliseconds] = nil },
      ->(p) { p.root[:duration_milliseconds] = "not-a-number" },
      ->(p) { p.root[:children].first[:duration_milliseconds] = Float::NAN },
      ->(p) { p.root[:children].first[:duration_milliseconds] = Rational(5, 4) },
      ->(p) do
        p.root[:children].first[:sql_timings].first[:duration_milliseconds] = Float::INFINITY
      end,
      ->(p) do
        p.root[:children].first[:sql_timings].first[:start_milliseconds] = BigDecimal("1.5")
      end,
      ->(p) { p.root[:children].first[:sql_timings].first[:parameters] = [["n", Float::NAN]] },
      ->(p) do
        p.root[:children].first[:custom_timings]["redis"].first[:duration_milliseconds] = Rational(
          1,
          2,
        )
      end,
      ->(p) { p.root[:children].first[:custom_timing_stats]["redis"][:duration] = Float::INFINITY },
      ->(p) { p[:custom_fields] = { "bd" => BigDecimal("9.99"), "rat" => Rational(7, 2) } },
    ]

    mutators.each do |mutate|
      page = build_standard_page
      mutate.call(page)
      assert_storage_equivalence(page)
    end
  end

  it "matches legacy output for non-standard objects, subclasses, and hashes with defaults" do
    allow(Rack::MiniProfiler.config).to receive(:max_sql_param_length).and_return(nil)

    evil_string =
      Class.new(String) do
        def to_json(*)
          '"hijacked"'
        end
      end
    custom_hash = Class.new(Hash)
    custom_array = Class.new(Array)
    custom_timer =
      Class.new(Rack::MiniProfiler::TimerStruct::Base) do
        def to_json(*)
          '{"hijacked":true}'
        end
      end
    custom_obj =
      Object.new.tap do |o|
        def o.to_s
          "custom-object"
        end

        def o.to_json(*)
          '{"leaked":true}'
        end
      end

    mutators = [
      ->(p) { p[:user] = evil_string.new("alice") },
      ->(p) do
        p.root[:children].first[:sql_timings].first[:formatted_command_string] = evil_string.new(
          "SELECT 1",
        )
      end,
      ->(p) do
        p.root[:children].first[:sql_timings].first[:parameters] = [[evil_string.new("k"), "v"]]
      end,
      ->(p) do
        p.root[:children].first[:sql_timings].first[:parameters] = [["k", evil_string.new("v")]]
      end,
      ->(p) { p.root[:children].first[:sql_timings].first[:parameters] = [["k", custom_obj]] },
      ->(p) { p[:custom_fields] = custom_hash[{ "a" => 1 }] },
      ->(p) { p[:custom_fields] = { "a" => custom_array.new([1, 2]) } },
      ->(p) { p[:custom_fields] = { evil_string.new("a") => 1 } },
      ->(p) { p[:extra_timer] = custom_timer.new(ok: true) },
      ->(p) do
        inner = build_standard_page
        inner[:memory_report] = "secret"
        inner[:flamegraph] = { "samples" => 1 }
        p[:nested_page] = inner
      end,
      ->(p) do
        # Hash with default value matching expected size (12) but missing real keys
        spoofed = Hash.new(0)
        12.times { |i| spoofed["bad_key_#{i}"] = custom_obj }
        p.root[:children].first[:sql_timings] << spoofed
      end,
      ->(p) do
        # Hash with default_proc on custom_timing_stats
        spoofed_stats = Hash.new { |_h, _k| 1 }
        spoofed_stats["bad1"] = custom_obj
        spoofed_stats["bad2"] = custom_obj
        p.root[:children].first[:custom_timing_stats]["evil"] = spoofed_stats
      end,
      ->(p) do
        # Hash with default value on Custom timer (size 4)
        spoofed_custom = Hash.new("ok")
        spoofed_custom[:start_milliseconds] = 1
        spoofed_custom[:duration_milliseconds] = 1
        spoofed_custom["extra1"] = custom_obj
        spoofed_custom["extra2"] = custom_obj
        p.root[:children].first[:custom_timings]["redis"] << spoofed_custom
      end,
    ]

    mutators.each do |mutate|
      page = build_standard_page
      mutate.call(page)
      assert_storage_equivalence(page)
    end
  end

  it "safely returns false from fast_storage_json? for BasicObject values" do
    page = build_standard_page
    page.root[:children] << BasicObject.new
    expect(page.send(:fast_storage_json?)).to be(false)

    page2 = build_standard_page
    page2.root[:children].first[:sql_timings] << BasicObject.new
    expect(page2.send(:fast_storage_json?)).to be(false)

    page3 = build_standard_page
    page3.root[:children].first[:custom_timings]["redis"] << BasicObject.new
    expect(page3.send(:fast_storage_json?)).to be(false)
  end

  it "matches legacy output across mixed key types, owner edge cases, flamegraph path, and cycles" do
    mutators = [
      ->(p) { p["user"] = "spoof" },
      ->(p) { p.attributes.delete(:user) },
      ->(p) { p[:user] = nil },
      ->(p) { p[:user] = "" },
      ->(p) { p[:user] = "   " },
      ->(p) { p[:user] = 12_345 },
      ->(p) { p[:user] = :admin },
      ->(p) { p[:user] = Object.new },
      ->(p) { p[:custom_fields] = { :a => 1, "a" => 2 } },
      ->(p) { p[:custom_fields] = { 1 => "one", "1" => "ONE" } },
      ->(p) { p.root[:children].first["name"] = "dup" },
      ->(p) { p.root[:children].first[:sql_timings].first["row_count"] = 99 },
      ->(p) { p.root[:children].first[:custom_timings][:sym_key] = [] },
      ->(p) { p.root[:children].first[:custom_timing_stats][:sym_key] = { count: 1, duration: 1 } },
      ->(p) do
        p[:request_path] = nil
        p[:flamegraph] = { "samples" => 1 }
      end,
      ->(p) { p[:self_ref] = p },
      ->(p) { p.root[:children] << p.root },
      ->(p) do
        sql = p.root[:children].first[:sql_timings].first
        sql[:parameters] = [["loop", sql]]
      end,
      ->(p) do
        shared = { "k" => "v" }
        p[:custom_fields] = { "a" => shared, "b" => shared }
      end,
    ]

    mutators.each do |mutate|
      page = build_standard_page
      mutate.call(page)
      assert_storage_equivalence(page)
    end
  end

  it "matches legacy fast-path cutoff and output at nesting depth boundaries" do
    build_nested_hash = ->(levels, leaf) do
      value = leaf
      levels.times { value = { "k" => value } }
      value
    end

    build_nested_array = ->(levels, leaf) do
      value = leaf
      levels.times { value = [value] }
      value
    end

    # Hash nesting boundary in custom_fields: 499 levels stays on fast path; 500 and 501 fall back.
    { 499 => true, 500 => false, 501 => false }.each do |levels, expected_fast|
      page = build_standard_page
      page[:custom_fields] = build_nested_hash.call(levels, 1)
      expect(page.send(:fast_storage_json?)).to be(expected_fast)
      assert_storage_equivalence(page)
    end

    # Empty hash leaf returns true before depth check at level 500 (499 wrappers around {}).
    { 499 => true, 500 => false }.each do |levels, expected_fast|
      page = build_standard_page
      page[:custom_fields] = build_nested_hash.call(levels, {})
      expect(page.send(:fast_storage_json?)).to be(expected_fast)
      assert_storage_equivalence(page)
    end

    # Array nesting boundary inside custom_fields (non-integer leaf and empty array leaf).
    { 498 => true, 499 => false, 500 => false }.each do |levels, expected_fast|
      page = build_standard_page
      page[:custom_fields] = { "arr" => build_nested_array.call(levels, "leaf") }
      expect(page.send(:fast_storage_json?)).to be(expected_fast)
      assert_storage_equivalence(page)
    end

    { 498 => true, 499 => false }.each do |levels, expected_fast|
      page = build_standard_page
      page[:custom_fields] = { "arr" => build_nested_array.call(levels, []) }
      expect(page.send(:fast_storage_json?)).to be(expected_fast)
      assert_storage_equivalence(page)
    end

    # Nested TimerStruct::Request children (each child adds depth across Array + Request).
    { 248 => true, 249 => true, 250 => false }.each do |child_depth, expected_fast|
      page = build_standard_page
      node = page.root
      node[:children] = []
      child_depth.times do |i|
        child = node.add_child("step_#{i}")
        child.record_time(0.1)
        node = child
      end
      expect(page.send(:fast_storage_json?)).to be(expected_fast)
      assert_storage_equivalence(page)
    end
  end

  it "matches legacy from_storage_json identically across adversarial JSON payloads" do
    base = JSON.parse(build_standard_page.to_storage_json)

    # Add extra dynamic/adversarial nested structures everywhere
    base["extra_page_field"] = { "nested" => [{ "deep" => 1 }] }
    base["flamegraph"] = { "frames" => { "123" => { "name" => "foo" } }, "raw" => [1, 2, 3] }
    base["custom_timing_stats"]["redis"]["extra_stat_map"] = { "keep_str" => true }
    base["custom_timing_stats"]["non_hash_stat"] = [{ "keep_str" => 1 }]
    base["root"]["key_values"] = { "kv" => { "inner" => "str" } }
    base["root"]["extra_req_map"] = { "keep_str" => 2 }
    base["root"]["children"] << [{ "non_hash_child" => true }]
    base["root"]["children"][0]["sql_timings"][0]["parameters"] = [
      ["payload", { "nested_key" => 1, "arr" => [{ "k" => "v" }] }],
    ]
    base["root"]["children"][0]["sql_timings"][0]["extra_sql_map"] = { "keep_str" => 3 }
    base["root"]["children"][0]["sql_timings"] << [{ "non_hash_sql" => true }]
    base["root"]["children"][0]["custom_timings"]["redis"][0]["extra_custom"] = { "keep_str" => 4 }
    base["root"]["children"][0]["custom_timings"]["redis"] << [{ "non_hash_custom" => true }]
    base["root"]["children"][0]["custom_timings"]["non_array"] = { "keep_str" => 5 }

    [JSON.generate(base), JSON.pretty_generate(base)].each do |raw|
      expected = LegacyStorageReference.from_storage_json(raw)
      actual = Rack::MiniProfiler::TimerStruct::Page.from_storage_json(raw)
      assert_deep_key_type_equality(actual.attributes, expected.attributes)
    end

    # Invalid/corrupt payloads must return nil identically
    [
      nil,
      123,
      "{",
      '{"id":"x","bad":"' + "\xFF" + '"}',
      "null",
      "[]",
      "{}",
      JSON.generate(base.merge("flamegraph" => { "a" => 1 }, "request_path" => nil)),
      JSON.generate(base.merge("root" => base["root"].merge("duration_milliseconds" => nil))),
    ].each do |raw|
      expect(Rack::MiniProfiler::TimerStruct::Page.from_storage_json(raw)).to eq(
        LegacyStorageReference.from_storage_json(raw),
      )
    end
  end
end
