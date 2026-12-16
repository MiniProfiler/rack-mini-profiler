# frozen_string_literal: true

require "securerandom"
require "rack/test"
require File.expand_path("../../../lib/mini_profiler_rails/railtie_methods", __FILE__)

def to_seconds(array)
  array.map! { |n, s, f| [n, s / 1000.0, f / 1000.0] }
  array
end

describe Rack::MiniProfilerRailsMethods do
  describe "#render_notification_handler" do
    before do
      allow(Process).to receive(:clock_gettime).and_return(0)
      Rack::MiniProfiler.create_current
      @current_timer = Rack::MiniProfiler.current.current_timer

      # SQL timings
      to_seconds(
        [
          ["SELECT A", 2, 04], # in node A
          ["SELECT B", 6, 15], # in node B
          ["SELECT E", 73, 77], # in node E
          ["SELECT F", 93, 96], # in node F
        ],
      ).each do |query, start, finish|
        allow(Process).to receive(:clock_gettime).and_return(finish)
        @current_timer.add_sql(query, finish - start, Rack::MiniProfiler.current.page_struct)
      end

      # Custom timings
      to_seconds(
        [
          ["custom1 D", 53, 55],
          ["custom1 D", 57, 60],
          ["custom2 D", 55, 57],
          ["custom1 F", 90, 99],
          ["custom1 B", 11, 16],
          ["custom1 B", 17, 19],
        ],
      ).each do |type, start, finish|
        allow(Process).to receive(:clock_gettime).and_return(finish)
        timing =
          @current_timer.add_custom(type, finish - start, Rack::MiniProfiler.current.page_struct)
        @custom_timings ||= {}
        @custom_timings[type] ||= []
        @custom_timings[type] << timing
      end

      # Request nodes that are created when rails fires an ActiveSupport
      # notification when a template is done rendering.
      # Templates are usually nested, so we attempt to rearrange the nodes
      # so that they're nested in the same way as the templates they represent.

      # The order of the nodes here is the same order of the AS notifications
      # we get for them when they're done rendering.
      # B finishes first, F finishes last

      # [name, start, finish] units are ms which are converted by `to_seconds` to seconds
      to_seconds(
        [["B", 5, 20], ["D", 50, 60], ["C", 40, 70], ["E", 70, 80], ["A", 0, 80], ["F", 90, 100]],
      ).each do |name, start, finish|
        allow(Process).to receive(:clock_gettime).and_return(finish)
        described_class.render_notification_handler(name, finish, start, name_as_description: true)
      end
      @nodes = { A: @current_timer.children[0], F: @current_timer.children[1] }
      @nodes.merge!(B: @nodes[:A].children[0], C: @nodes[:A].children[1], E: @nodes[:A].children[2])
      @nodes.merge!(D: @nodes[:C].children[0])

      # This is how the nodes should be nested after they do through
      # render_notification_handler:
      #  ['A', 0, 80],
      #      ['B', 5, 20],
      #      ['C', 40, 70],
      #          ['D', 50, 60],
      #      ['E', 70, 80],
      #  ['F', 90, 100]
      # A is parent for B, C and E
      # C is parent for D
      # A and F are siblings
    end

    it "is able to nest the nodes correctly" do
      @nodes.each { |key, node| expect(key.to_s).to eq(node.name) }
      top_nodes = @current_timer.children
      expect(top_nodes.map(&:name)).to eq(%w[A F])
      expect(@nodes[:A].children.map(&:name)).to eq(%w[B C E])
      expect(@nodes[:C].children.map(&:name)).to eq(%w[D])

      without_children = %i[B D E F]
      without_children.each { |name| expect(@nodes[name].children).to eq([]) }
    end

    it "corrects the duration_milliseconds and duration_without_children_milliseconds attributes for the nodes" do
      dm = :duration_milliseconds
      dwcm = :duration_without_children_milliseconds

      expect(@nodes[:A][dm].round).to eq(80)
      expect(@nodes[:A][dwcm].round).to eq(80 - (15 + 30 + 10))

      expect(@nodes[:B][dm].round).to eq(15)
      expect(@nodes[:B][dwcm].round).to eq(15)

      expect(@nodes[:C][dm].round).to eq(30)
      expect(@nodes[:C][dwcm].round).to eq(30 - 10)

      expect(@nodes[:D][dm].round).to eq(10)
      expect(@nodes[:D][dwcm].round).to eq(10)

      expect(@nodes[:E][dm].round).to eq(10)
      expect(@nodes[:E][dwcm].round).to eq(10)

      expect(@nodes[:F][dm].round).to eq(10)
      expect(@nodes[:F][dwcm].round).to eq(10)
    end

    it "moves sql timings to the correct nodes" do
      %i[A B E F].each do |name|
        sql_timings = @nodes[name].sql_timings
        expect(sql_timings.size).to eq(1)
        expect(sql_timings[0][:formatted_command_string]).to eq("SELECT #{name}")
      end
      expect(@current_timer.sql_timings).to eq([])
    end

    it "moves custom timings to the correct nodes" do
      ct = :custom_timings
      cts = :custom_timing_stats

      expect(@nodes[:D][ct].size).to eq(2)
      expect(@nodes[:D][cts].size).to eq(2)
      expect(@nodes[:D][ct]["custom1 D"].size).to eq(2)
      expect(@nodes[:D][ct]["custom1 D"]).to eq(@custom_timings["custom1 D"])
      expect(@nodes[:D][cts]["custom1 D"][:count]).to eq(2)
      expect((@nodes[:D][cts]["custom1 D"][:duration] * 1000).round).to eq(2 + 3)

      expect(@nodes[:D][ct]["custom2 D"].size).to eq(1)
      expect(@nodes[:D][ct]["custom2 D"]).to eq(@custom_timings["custom2 D"])
      expect(@nodes[:D][cts]["custom2 D"][:count]).to eq(1)
      expect((@nodes[:D][cts]["custom2 D"][:duration] * 1000).round).to eq(2)

      expect(@nodes[:F][ct].size).to eq(1)
      expect(@nodes[:F][cts].size).to eq(1)
      expect(@nodes[:F][ct]["custom1 F"].size).to eq(1)
      expect(@nodes[:F][ct]["custom1 F"]).to eq(@custom_timings["custom1 F"])
      expect(@nodes[:F][cts]["custom1 F"][:count]).to eq(1)
      expect((@nodes[:F][cts]["custom1 F"][:duration] * 1000).round).to eq(9)

      expect(@nodes[:B][ct].size).to eq(1)
      expect(@nodes[:B][cts].size).to eq(1)
      expect(@nodes[:B][ct]["custom1 B"].size).to eq(2)
      expect(@nodes[:B][ct]["custom1 B"]).to eq(@custom_timings["custom1 B"])
      expect(@nodes[:B][cts]["custom1 B"][:count]).to eq(2)
      expect((@nodes[:B][cts]["custom1 B"][:duration] * 1000).round).to eq(5 + 2)

      expect(@current_timer[ct]).to eq({})
      expect(@current_timer[cts]).to eq({})
    end

    it "updates parent links, depths, flags, and durations consistently" do
      expect(@current_timer[:has_children]).to eq(true)
      expect(@current_timer[:has_sql_timings]).to eq(false)
      expect(@current_timer[:sql_timings_duration_milliseconds]).to be_within(0.0001).of(0)

      expect(@nodes[:A][:has_children]).to eq(true)
      expect(@nodes[:A][:depth]).to eq(1)
      expect(@nodes[:A].parent).to equal(@current_timer)
      expect(@nodes[:A][:parent_timing_id]).to eq(@current_timer[:id])

      expect(@nodes[:C][:has_children]).to eq(true)
      expect(@nodes[:C][:depth]).to eq(2)
      expect(@nodes[:C].parent).to equal(@nodes[:A])
      expect(@nodes[:C][:parent_timing_id]).to eq(@nodes[:A][:id])

      expect(@nodes[:D][:has_children]).to eq(false)
      expect(@nodes[:D][:depth]).to eq(3)
      expect(@nodes[:D].parent).to equal(@nodes[:C])
      expect(@nodes[:D][:parent_timing_id]).to eq(@nodes[:C][:id])

      %i[A B E F].each do |name|
        node = @nodes[name]
        sql = node.sql_timings.first
        expect(node[:has_sql_timings]).to eq(true)
        expect(node[:sql_timings_duration_milliseconds]).to be_within(0.0001).of(
          sql[:duration_milliseconds],
        )
        expect(sql.parent).to equal(node)
        expect(sql[:parent_timing_id]).to eq(node[:id])
      end
      %i[C D].each do |name|
        expect(@nodes[name][:has_sql_timings]).to eq(false)
        expect(@nodes[name][:sql_timings_duration_milliseconds]).to eq(0)
      end

      @nodes[:D][:custom_timings].each_value do |timings|
        timings.each do |custom|
          expect(custom.parent).to equal(@nodes[:D])
          expect(custom[:parent_timing_id]).to eq(@nodes[:D][:id])
        end
      end
    end
  end

  describe "#render_notification_handler partial partitioning" do
    before do
      allow(Process).to receive(:clock_gettime).and_return(0)
      Rack::MiniProfiler.create_current
      @current_timer = Rack::MiniProfiler.current.current_timer
      @page = Rack::MiniProfiler.current.page_struct
    end

    after { Rack::MiniProfiler.current = nil }

    it "partitions kept and moved children, sql timings, and custom timings accurately" do
      # SQL before all partials (stays on current) and inside [10, 50]
      allow(Process).to receive(:clock_gettime).and_return(0.001)
      sql_outside = @current_timer.add_sql("SELECT outside", 0.5, @page)
      allow(Process).to receive(:clock_gettime).and_return(0.025)
      sql_inside_1 = @current_timer.add_sql("SELECT inside 1", 3.0, @page)
      allow(Process).to receive(:clock_gettime).and_return(0.040)
      sql_inside_2 = @current_timer.add_sql("SELECT inside 2", 4.0, @page)

      # Custom timings: partial category (with commands: 50), all-moved category, untouched category
      allow(Process).to receive(:clock_gettime).and_return(0.001)
      redis_outside = @current_timer.add_custom("Redis", 0.4, @page, commands: 1)
      untouched = @current_timer.add_custom("Cache", 0.2, @page)

      allow(Process).to receive(:clock_gettime).and_return(0.030)
      redis_inside = @current_timer.add_custom("Redis", 3.5, @page, commands: 50)
      all_moved = @current_timer.add_custom("Search", 2.5, @page)

      # Pre-existing child outside [10, 50] and child inside [10, 50]
      allow(Process).to receive(:clock_gettime).and_return(0.008)
      described_class.render_notification_handler(
        "outside_partial",
        0.008,
        0.002,
        name_as_description: true,
      )
      allow(Process).to receive(:clock_gettime).and_return(0.035)
      described_class.render_notification_handler(
        "inside_partial",
        0.035,
        0.020,
        name_as_description: true,
      )

      # Now render outer partial spanning [10ms, 50ms]
      allow(Process).to receive(:clock_gettime).and_return(0.050)
      described_class.render_notification_handler("outer", 0.050, 0.010, name_as_description: true)

      expect(@current_timer.children.map(&:name)).to eq(%w[outside_partial outer])
      expect(@current_timer[:has_children]).to eq(true)
      outer = @current_timer.children[1]
      expect(outer.children.map(&:name)).to eq(%w[inside_partial])
      expect(outer[:has_children]).to eq(true)
      expect(outer.children[0][:depth]).to eq(2)
      expect(outer.children[0].parent).to equal(outer)
      expect(outer.children[0][:parent_timing_id]).to eq(outer[:id])
      expect(outer[:duration_without_children_milliseconds]).to be_within(0.01).of(40.0 - 15.0)

      # SQL: outside kept on current, inside_1 moved into inside_partial (20..35), inside_2 moved into outer (10..50)
      inside_partial = outer.children[0]
      expect(@current_timer.sql_timings).to eq([sql_outside])
      expect(@current_timer[:has_sql_timings]).to eq(true)
      expect(@current_timer[:sql_timings_duration_milliseconds]).to be_within(0.0001).of(0.5)

      expect(inside_partial.sql_timings).to eq([sql_inside_1])
      expect(inside_partial[:has_sql_timings]).to eq(true)
      expect(inside_partial[:sql_timings_duration_milliseconds]).to be_within(0.0001).of(3.0)
      expect(sql_inside_1.parent).to equal(inside_partial)
      expect(sql_inside_1[:parent_timing_id]).to eq(inside_partial[:id])

      expect(outer.sql_timings).to eq([sql_inside_2])
      expect(outer[:has_sql_timings]).to eq(true)
      expect(outer[:sql_timings_duration_milliseconds]).to be_within(0.0001).of(4.0)
      expect(sql_inside_2.parent).to equal(outer)
      expect(sql_inside_2[:parent_timing_id]).to eq(outer[:id])

      # Custom: Redis partially kept on current and moved to inside_partial (20..35),
      # Search all moved to inside_partial and removed from current, Cache untouched on current
      expect(@current_timer[:custom_timings]).to eq(
        "Redis" => [redis_outside],
        "Cache" => [untouched],
      )
      expect(@current_timer[:custom_timing_stats]["Redis"][:count]).to eq(1)
      expect(@current_timer[:custom_timing_stats]["Redis"][:duration]).to be_within(0.0001).of(0.4)
      expect(@current_timer[:custom_timing_stats]["Cache"][:count]).to eq(1)
      expect(@current_timer[:custom_timing_stats]).not_to have_key("Search")

      expect(inside_partial[:custom_timings]).to eq(
        "Redis" => [redis_inside],
        "Search" => [all_moved],
      )
      expect(inside_partial[:custom_timing_stats]["Redis"][:count]).to eq(50)
      expect(inside_partial[:custom_timing_stats]["Redis"][:duration]).to be_within(0.0001).of(3.5)
      expect(inside_partial[:custom_timing_stats]["Search"][:count]).to eq(1)
      expect(inside_partial[:custom_timing_stats]["Search"][:duration]).to be_within(0.0001).of(2.5)
      expect(redis_inside.parent).to equal(inside_partial)
      expect(redis_inside[:parent_timing_id]).to eq(inside_partial[:id])
      expect(all_moved.parent).to equal(inside_partial)
      expect(all_moved[:parent_timing_id]).to eq(inside_partial[:id])
      expect(outer[:custom_timings]).to eq({})
      expect(outer[:custom_timing_stats]).to eq({})
    end
  end

  it "#get_webpacker_assets_path returns webpacker public_output_path if webpacker exists" do
    expect(described_class.get_webpacker_assets_path()).to eq(nil)
    ENV["RAILS_ENV"] = "test"
    require "rails"
    require "webpacker"
    tmp_path = Pathname.new("/tmp/rails_root_#{SecureRandom.hex}")
    FileUtils.mkdir(tmp_path)
    Webpacker.instance =
      Webpacker::Instance.new(
        root_path: tmp_path,
        config_path: Pathname.new(File.expand_path("../fixtures/webpacker.yml", __dir__)),
      )
    expect(described_class.get_webpacker_assets_path()).to eq("/some/assets/path")
  ensure
    FileUtils.rm_rf(tmp_path)
  end
end
