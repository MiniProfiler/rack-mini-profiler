# frozen_string_literal: true

require "spec_helper"
require "objspace"
require "active_support"
require "active_support/notifications"
require "rails"
require File.expand_path("../../../lib/mini_profiler_rails/railtie", __FILE__)

describe "Rack::MiniProfilerRails performance optimizations" do
  let(:test_event_prefix) { "mp_perf_test_#{object_id}" }

  def snapshot_tree(node)
    {
      name: node[:name],
      depth: node[:depth],
      has_children: node[:has_children],
      has_sql_timings: node[:has_sql_timings],
      duration_ms: node[:duration_milliseconds].round(4),
      duration_without_children_ms: node[:duration_without_children_milliseconds].round(4),
      sql_duration_ms: node[:sql_timings_duration_milliseconds].round(4),
      sqls:
        node[:sql_timings].map do |sql|
          {
            cmd: sql[:formatted_command_string],
            duration_ms: sql[:duration_milliseconds].round(4),
            parent_matches: sql.parent.equal?(node) && sql[:parent_timing_id] == node[:id],
          }
        end,
      custom_timings:
        node[:custom_timings].transform_values do |timings|
          timings.map do |custom|
            {
              type: custom[:type],
              duration_ms: custom[:duration_milliseconds].round(4),
              commands: custom[:commands],
              parent_matches: custom.parent.equal?(node) && custom[:parent_timing_id] == node[:id],
            }
          end
        end,
      custom_stats:
        node[:custom_timing_stats].transform_values do |stats|
          { count: stats[:count], duration: stats[:duration].round(4) }
        end,
      children:
        node[:children].map do |child|
          snapshot_tree(child).merge(
            parent_matches: child.parent.equal?(node) && child[:parent_timing_id] == node[:id],
          )
        end,
    }
  end

  after do
    Rack::MiniProfiler.current = nil
    Process.back_to_normal
  end

  describe "default backtrace_includes regex" do
    it "anchors default backtrace_includes with \\A instead of ^" do
      had_initialized = Rack::MiniProfilerRails.instance_variable_defined?(:@already_initialized)
      saved_initialized =
        had_initialized ? Rack::MiniProfilerRails.instance_variable_get(:@already_initialized) : nil
      saved_includes = Rack::MiniProfiler.config.backtrace_includes
      saved_remove = Rack::MiniProfiler.config.backtrace_remove
      saved_storage = Rack::MiniProfiler.config.storage
      saved_storage_options = Rack::MiniProfiler.config.storage_options
      saved_pre_auth = Rack::MiniProfiler.config.pre_authorize_cb
      saved_skip_schema = Rack::MiniProfiler.config.skip_schema_queries
      saved_skip_paths = Rack::MiniProfiler.config.skip_paths&.dup
      saved_auth_mode = Rack::MiniProfiler.config.authorization_mode

      begin
        Rack::MiniProfilerRails.remove_instance_variable(:@already_initialized) if had_initialized

        middleware = Object.new
        def middleware.insert(*) = nil
        app = Struct.new(:config, :middleware).new(Object.new, middleware)
        allow(Rails).to receive(:root).and_return(Pathname.new("/project"))
        env_class =
          if defined?(ActiveSupport::EnvironmentInquirer)
            ActiveSupport::EnvironmentInquirer
          else
            ActiveSupport::StringInquirer
          end
        allow(Rails).to receive(:env).and_return(env_class.new("development"))
        allow(Rack::MiniProfilerRails).to receive(:subscribe)

        Rack::MiniProfilerRails.initialize!(app)

        Rack::MiniProfiler::CacheTimings::EVENTS.each do |event|
          expect(Rack::MiniProfilerRails).to have_received(:subscribe).with(event)
        end
        expect(Rack::MiniProfiler.config.backtrace_includes).to eq([%r{\A/?(app|config|lib|test)}])

        regex = Rack::MiniProfiler.config.backtrace_includes.first
        expect(regex.source).to start_with('\A')
        expect(regex.match?("app/models/user.rb:10")).to eq(true)
        expect(regex.match?("/config/routes.rb:1")).to eq(true)
        expect(regex.match?("lib/foo.rb:2")).to eq(true)
        expect(regex.match?("test/models/user_test.rb:5")).to eq(true)
        expect(regex.match?("/gems/activerecord/lib/base.rb:1")).to eq(false)
        expect(regex.match?("/gems/foo.rb:1\napp/models/user.rb:2")).to eq(false)
      ensure
        if had_initialized
          Rack::MiniProfilerRails.instance_variable_set(:@already_initialized, saved_initialized)
        elsif Rack::MiniProfilerRails.instance_variable_defined?(:@already_initialized)
          Rack::MiniProfilerRails.remove_instance_variable(:@already_initialized)
        end
        Rack::MiniProfiler.config.backtrace_includes = saved_includes
        Rack::MiniProfiler.config.backtrace_remove = saved_remove
        Rack::MiniProfiler.config.storage = saved_storage
        Rack::MiniProfiler.config.storage_options = saved_storage_options
        Rack::MiniProfiler.config.pre_authorize_cb = saved_pre_auth
        Rack::MiniProfiler.config.skip_schema_queries = saved_skip_schema
        Rack::MiniProfiler.config.skip_paths = saved_skip_paths
        Rack::MiniProfiler.config.authorization_mode = saved_auth_mode
      end
    end
  end

  describe "silenceable Rack::MiniProfilerRails.subscribe" do
    let(:event_name) { "#{test_event_prefix}.subscribe" }

    it "silences the subscriber when unprofiled or measure is false on monotonic_subscribe" do
      calls = []
      sub =
        Rack::MiniProfilerRails.subscribe(event_name) do |name, start, finish, id, payload|
          calls << [name, start, finish, id, payload]
        end

      begin
        expect(sub.delegate).to respond_to(:silenced?)

        Rack::MiniProfiler.current = nil
        expect(sub.delegate.silenced?(event_name)).to eq(true)
        expect(ActiveSupport::Notifications.notifier.listening?(event_name)).to eq(false)
        ActiveSupport::Notifications.instrument(event_name, foo: 1) {}
        expect(calls).to be_empty

        ctx = Rack::MiniProfiler.create_current
        ctx.measure = false
        expect(sub.delegate.silenced?(event_name)).to eq(true)
        expect(ActiveSupport::Notifications.notifier.listening?(event_name)).to eq(false)
        ActiveSupport::Notifications.instrument(event_name, foo: 2) {}
        expect(calls).to be_empty

        ctx.measure = true
        expect(sub.delegate.silenced?(event_name)).to eq(false)
        expect(ActiveSupport::Notifications.notifier.listening?(event_name)).to eq(true)
        ActiveSupport::Notifications.instrument(event_name, foo: 3) {}
        expect(calls.length).to eq(1)
        expect(calls[0][0]).to eq(event_name)
        expect(calls[0][1]).to be_a(Float)
        expect(calls[0][2]).to be_a(Float)
        expect(calls[0][4]).to eq(foo: 3)
      ensure
        ActiveSupport::Notifications.unsubscribe(sub)
      end
    end

    it "silences and converts start/finish to floats on the fallback subscribe path" do
      calls = []
      fallback_event = "#{test_event_prefix}.fallback"
      allow(ActiveSupport::Notifications).to receive(:respond_to?).and_call_original
      allow(ActiveSupport::Notifications).to receive(:respond_to?).with(
        :monotonic_subscribe,
      ).and_return(false)

      sub =
        Rack::MiniProfilerRails.subscribe(fallback_event) do |name, start, finish, id, payload|
          calls << [name, start, finish, id, payload]
        end

      begin
        expect(sub.delegate).to respond_to(:silenced?)

        Rack::MiniProfiler.current = nil
        expect(sub.delegate.silenced?(fallback_event)).to eq(true)
        ActiveSupport::Notifications.instrument(fallback_event, bar: 1) {}
        expect(calls).to be_empty

        ctx = Rack::MiniProfiler.create_current
        ctx.measure = true
        expect(sub.delegate.silenced?(fallback_event)).to eq(false)
        ActiveSupport::Notifications.instrument(fallback_event, bar: 2) {}

        expect(calls.length).to eq(1)
        expect(calls[0][0]).to eq(fallback_event)
        expect(calls[0][1]).to be_a(Float)
        expect(calls[0][2]).to be_a(Float)
        expect(calls[0][4]).to eq(bar: 2)
      ensure
        ActiveSupport::Notifications.unsubscribe(sub)
      end
    end
  end

  describe Rack::MiniProfilerRails::RenderSubscriber do
    let(:partial_event) { "#{test_event_prefix}.render_partial" }
    let(:template_event) { "#{test_event_prefix}.render_template" }
    let(:subscriber) { described_class.new }

    before do
      @subs = [
        Rack::MiniProfilerRails.subscribe(partial_event, subscriber),
        Rack::MiniProfilerRails.subscribe(template_event, subscriber),
      ]
    end

    after { @subs.each { |s| ActiveSupport::Notifications.unsubscribe(s) } }

    it "is silenced when unprofiled or measure is false" do
      Rack::MiniProfiler.current = nil
      expect(subscriber.silenced?(partial_event)).to eq(true)
      expect(ActiveSupport::Notifications.notifier.listening?(partial_event)).to eq(false)

      ctx = Rack::MiniProfiler.create_current
      ctx.measure = false
      expect(subscriber.silenced?(partial_event)).to eq(true)
      expect(ActiveSupport::Notifications.notifier.listening?(partial_event)).to eq(false)

      ctx.measure = true
      expect(subscriber.silenced?(partial_event)).to eq(false)
      expect(ActiveSupport::Notifications.notifier.listening?(partial_event)).to eq(true)
    end

    def run_workload(clock_step:, mode:)
      Process.clock_set(1.0)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer
      page = ctx.page_struct

      advance = ->(ms) do
        Process.clock_set(Process.clock_gettime(Process::CLOCK_MONOTONIC) + ms / 1000.0)
      end

      # Pre-existing entries on parent before any render starts
      advance.call(2.0)
      timer.add_sql("SELECT pre_existing", 1.0, page)
      timer.add_custom("Redis", 0.5, page, commands: 2)
      timer.add_custom("Cache", 0.3, page)

      render =
        lambda do |event, identifier, &blk|
          if mode == :evented
            ActiveSupport::Notifications.instrument(event, identifier: identifier, &blk)
          else
            s = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            blk.call
            f = Process.clock_gettime(Process::CLOCK_MONOTONIC)
            Rack::MiniProfilerRails.render_notification_handler(
              Rack::MiniProfilerRails.shorten_identifier(identifier),
              f,
              s,
            )
          end
        end

      # Outer template containing sibling partials, nested partials, a step, SQL, and custom timings
      advance.call(clock_step)
      render.call(template_event, "/app/views/posts/index.html.erb") do
        advance.call(clock_step)
        timer.add_sql("SELECT template_before", 1.0, page)

        # 5 sibling partials
        5.times do |idx|
          advance.call(clock_step)
          render.call(partial_event, "/app/views/posts/_item_#{idx}.html.erb") do
            advance.call(clock_step)
            timer.add_sql("SELECT item_#{idx}", 1.2, page)
            if idx.even?
              advance.call(clock_step)
              timer.add_custom("Redis", 0.4, page, commands: idx + 1)
            end
            if idx == 2
              # Nested sub-partials inside sibling #2
              advance.call(clock_step)
              render.call(partial_event, "/app/views/posts/_nested_a.html.erb") do
                advance.call(clock_step)
                timer.add_sql("SELECT nested_a", 0.8, page)
                timer.add_custom("Search", 1.5, page)
                advance.call(clock_step)
                render.call(partial_event, "/app/views/posts/_deep.html.erb") do
                  advance.call(clock_step)
                  timer.add_sql("SELECT deep", 0.6, page)
                  advance.call(clock_step)
                end
                advance.call(clock_step)
              end

              # Step inside sibling #2
              advance.call(clock_step)
              Rack::MiniProfiler.step("helper_step") do
                advance.call(clock_step)
                ctx.current_timer.add_sql("SELECT in_step", 0.7, page)
                advance.call(clock_step)
              end
            end
            advance.call(clock_step)
          end
        end

        advance.call(clock_step)
        timer.add_sql("SELECT template_after", 1.1, page)
        advance.call(clock_step)
      end

      # Sibling partial after template
      advance.call(clock_step)
      render.call(partial_event, "/app/views/layouts/_footer.html.erb") do
        advance.call(clock_step)
        timer.add_custom("Redis", 0.9, page, commands: 3)
        advance.call(clock_step)
      end

      snapshot_tree(timer)
    end

    it "produces an identical timing tree to full-scan render_notification_handler for sibling and nested renders" do
      expected = run_workload(clock_step: 2.0, mode: :full_scan)
      Rack::MiniProfiler.current = nil
      actual = run_workload(clock_step: 2.0, mode: :evented)

      expect(actual).to eq(expected)
    end

    it "produces an identical tree for overlapping non-LIFO handles" do
      run_overlapping =
        lambda do |mode|
          Process.clock_set(1.0)
          ctx = Rack::MiniProfiler.create_current
          timer = ctx.current_timer
          page = ctx.page_struct

          if mode == :evented
            p1 = { identifier: "/app/views/a/_one.html.erb" }
            p2 = { identifier: "/app/views/a/_two.html.erb" }
            h1 = ActiveSupport::Notifications.instrumenter.build_handle(partial_event, p1)
            h2 = ActiveSupport::Notifications.instrumenter.build_handle(partial_event, p2)

            Process.clock_set(1.010)
            h1.start
            Process.clock_set(1.015)
            timer.add_sql("SELECT in_one", 2.0, page)
            Process.clock_set(1.020)
            h2.start
            Process.clock_set(1.025)
            timer.add_sql("SELECT in_overlap", 2.0, page)
            Process.clock_set(1.030)
            h1.finish
            Process.clock_set(1.035)
            timer.add_sql("SELECT in_two_only", 2.0, page)
            Process.clock_set(1.040)
            h2.finish
          else
            Process.clock_set(1.015)
            timer.add_sql("SELECT in_one", 2.0, page)
            Process.clock_set(1.025)
            timer.add_sql("SELECT in_overlap", 2.0, page)
            Process.clock_set(1.030)
            Rack::MiniProfilerRails.render_notification_handler("a/_one.html.erb", 1.030, 1.010)
            Process.clock_set(1.035)
            timer.add_sql("SELECT in_two_only", 2.0, page)
            Process.clock_set(1.040)
            Rack::MiniProfilerRails.render_notification_handler("a/_two.html.erb", 1.040, 1.020)
          end

          snapshot_tree(timer)
        end

      expected = run_overlapping.call(:full_scan)
      Rack::MiniProfiler.current = nil
      actual = run_overlapping.call(:evented)

      expect(actual).to eq(expected)
    end

    it "does not steal a prior sibling partial or SQL query that finished in the same millisecond" do
      Process.clock_set(1.000)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer
      page = ctx.page_struct

      # SQL finishing at 1.0051 (int ms = 5)
      Process.clock_set(1.0051)
      pre_sql = timer.add_sql("SELECT before_partials", 0.1, page)

      # First sibling partial: 1.0052 .. 1.0054 (0.2ms, int ms = 5)
      Process.clock_set(1.0052)
      ActiveSupport::Notifications.instrument(
        partial_event,
        identifier: "/app/views/x/_first.html.erb",
      ) { Process.clock_set(1.0054) }

      # Second sibling partial: 1.0055 .. 1.0059 (0.4ms, int ms = 5 — wider window in same int ms!)
      Process.clock_set(1.0055)
      ActiveSupport::Notifications.instrument(
        partial_event,
        identifier: "/app/views/x/_second.html.erb",
      ) do
        Process.clock_set(1.0057)
        timer.add_sql("SELECT inside_second", 0.1, page)
        Process.clock_set(1.0059)
      end

      expect(timer[:children].map(&:name)).to eq(
        ["Rendering: x/_first.html.erb", "Rendering: x/_second.html.erb"],
      )
      expect(timer[:sql_timings]).to eq([pre_sql])
      expect(timer[:children][0][:children]).to be_empty
      expect(timer[:children][1][:children]).to be_empty
      expect(timer[:children][1][:sql_timings].map { |s| s[:formatted_command_string] }).to eq(
        ["SELECT inside_second"],
      )
    end

    it "falls back to full scan when current_timer changes between start and finish" do
      Process.clock_set(1.000)
      ctx = Rack::MiniProfiler.create_current
      root = ctx.current_timer
      page = ctx.page_struct
      other_timer = root.add_child("other_step")

      Process.clock_set(1.010)
      ActiveSupport::Notifications.instrument(
        partial_event,
        identifier: "/app/views/x/_switched.html.erb",
      ) do
        ctx.current_timer = other_timer
        Process.clock_set(1.020)
        other_timer.add_sql("SELECT on_other", 2.0, page)
        Process.clock_set(1.030)
      end

      expect(other_timer[:children].map(&:name)).to eq(["Rendering: x/_switched.html.erb"])
      node = other_timer[:children].first
      expect(node[:sql_timings].map { |s| s[:formatted_command_string] }).to eq(["SELECT on_other"])
      expect(other_timer[:sql_timings]).to be_empty
    end

    it "cleans up the render stack when an exception is raised inside a render" do
      Process.clock_set(1.000)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer
      page = ctx.page_struct

      expect do
        Process.clock_set(1.010)
        ActiveSupport::Notifications.instrument(
          partial_event,
          identifier: "/app/views/x/_boom.html.erb",
        ) do
          Process.clock_set(1.020)
          timer.add_sql("SELECT before_boom", 2.0, page)
          Process.clock_set(1.025)
          raise "render failed"
        end
      end.to raise_error(RuntimeError, "render failed")

      expect(ctx.render_stack).to be_empty
      expect(timer[:children].map(&:name)).to eq(["Rendering: x/_boom.html.erb"])
      expect(timer[:children].first[:sql_timings].size).to eq(1)

      # Subsequent renders continue to work cleanly
      Process.clock_set(1.040)
      ActiveSupport::Notifications.instrument(
        partial_event,
        identifier: "/app/views/x/_after.html.erb",
      ) { Process.clock_set(1.050) }
      expect(timer[:children].map(&:name)).to eq(
        ["Rendering: x/_boom.html.erb", "Rendering: x/_after.html.erb"],
      )
    end

    it "handles profiling stopping mid-render without leaking stack state" do
      Process.clock_set(1.000)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer

      Process.clock_set(1.010)
      ActiveSupport::Notifications.instrument(
        partial_event,
        identifier: "/app/views/x/_stop.html.erb",
      ) do
        ctx.measure = false
        Process.clock_set(1.020)
      end

      expect(ctx.render_stack).to be_empty
      expect(timer[:children]).to be_empty

      ctx.measure = true
      Process.clock_set(1.030)
      ActiveSupport::Notifications.instrument(
        partial_event,
        identifier: "/app/views/x/_clear.html.erb",
      ) do
        Rack::MiniProfiler.current = nil
        Process.clock_set(1.040)
      end

      expect(Thread.current[:mini_profiler_render_stack]).to be_nil
      next_ctx = Rack::MiniProfiler.create_current
      expect(next_ctx.render_stack).to be_nil
    end

    it "does not retain an abandoned mark across requests when another subscriber raises during delivery" do
      should_raise = true
      raising_class =
        Class.new do
          define_method(:start) { |_name, _id, _payload| raise "subscriber failed" if should_raise }

          define_method(:finish) { |_name, _id, _payload| nil }
        end
      raising_subscriber = raising_class.new

      other_sub = ActiveSupport::Notifications.subscribe(partial_event, raising_subscriber)
      begin
        Process.clock_set(1.000)
        ctx1 = Rack::MiniProfiler.create_current
        page1 = ctx1.page_struct
        abandoned_payload = { identifier: "/app/views/x/_abandoned.html.erb" }

        expect do
          Process.clock_set(1.010)
          ActiveSupport::Notifications.instrument(partial_event, abandoned_payload) do
            Process.clock_set(1.020)
          end
        end.to raise_error(RuntimeError, "subscriber failed")

        # Confirm our start ran and pushed a mark, while finish was skipped.
        expect(ctx1.render_stack.size).to eq(1)
        abandoned_mark = ctx1.render_stack.first
        expect(abandoned_mark.payload).to equal(abandoned_payload)

        # Even if the error is rescued within the same request, later renders still attribute cleanly.
        should_raise = false
        Process.clock_set(1.030)
        ActiveSupport::Notifications.instrument(
          partial_event,
          identifier: "/app/views/x/_recovered_same_req.html.erb",
        ) do
          Process.clock_set(1.035)
          ctx1.current_timer.add_sql("SELECT same_req", 1.0, page1)
          Process.clock_set(1.040)
        end
        expect(ctx1.current_timer[:children].map(&:name)).to eq(
          ["Rendering: x/_recovered_same_req.html.erb"],
        )
        recovered_child = ctx1.current_timer[:children].first
        expect(recovered_child[:sql_timings].map { |s| s[:formatted_command_string] }).to eq(
          ["SELECT same_req"],
        )

        # End request 1 and start request 2 on the same thread.
        Rack::MiniProfiler.current = nil
        Process.clock_set(2.000)
        ctx2 = Rack::MiniProfiler.create_current
        timer2 = ctx2.current_timer
        page2 = ctx2.page_struct

        expect(ctx2.render_stack).to be_nil
        expect(Thread.current[:mini_profiler_render_stack]).to be_nil

        # The abandoned mark lives only on the finished request's context. Neither the
        # subscriber nor thread-local state holds it, so it is released with ctx1.
        expect(subscriber.instance_variables).to be_empty
        thread_values = Thread.current.keys.map { |k| Thread.current[k] }
        expect(thread_values.none? { |v| v.equal?(ctx1) || v.equal?(abandoned_mark) }).to eq(true)
        expect(ctx1.render_stack).to eq([abandoned_mark])

        # Subsequent renders in request 2 attribute accurately.
        Process.clock_set(2.010)
        ActiveSupport::Notifications.instrument(
          template_event,
          identifier: "/app/views/x/show.html.erb",
        ) do
          Process.clock_set(2.015)
          ActiveSupport::Notifications.instrument(
            partial_event,
            identifier: "/app/views/x/_next_req.html.erb",
          ) do
            Process.clock_set(2.020)
            timer2.add_sql("SELECT next_req", 1.5, page2)
            Process.clock_set(2.025)
          end
          Process.clock_set(2.030)
        end

        expect(ctx2.render_stack).to be_empty
        expect(timer2[:children].map(&:name)).to eq(["Rendering: x/show.html.erb"])
        nested = timer2[:children].first[:children]
        expect(nested.map(&:name)).to eq(["Rendering: x/_next_req.html.erb"])
        expect(nested.first[:sql_timings].map { |s| s[:formatted_command_string] }).to eq(
          ["SELECT next_req"],
        )
        expect(timer2[:sql_timings]).to be_empty
      ensure
        ActiveSupport::Notifications.unsubscribe(other_sub)
      end
    end

    it "isolates render stacks across nested profiling contexts on the same thread" do
      Process.clock_set(1.000)
      outer_ctx = Rack::MiniProfiler.create_current
      outer_timer = outer_ctx.current_timer
      outer_page = outer_ctx.page_struct

      Process.clock_set(1.010)
      ActiveSupport::Notifications.instrument(
        template_event,
        identifier: "/app/views/outer/index.html.erb",
      ) do
        Process.clock_set(1.015)
        outer_timer.add_sql("SELECT outer_sql", 1.0, outer_page)

        inner_ctx = Rack::MiniProfiler.create_current
        begin
          Process.clock_set(1.020)
          ActiveSupport::Notifications.instrument(
            partial_event,
            identifier: "/app/views/inner/_part.html.erb",
          ) do
            Process.clock_set(1.025)
            inner_ctx.current_timer.add_sql("SELECT inner_sql", 1.0, inner_ctx.page_struct)
            Process.clock_set(1.030)
          end
        ensure
          Rack::MiniProfiler.current = outer_ctx
        end

        expect(inner_ctx.render_stack).to be_empty
        expect(inner_ctx.current_timer[:children].map(&:name)).to eq(
          ["Rendering: inner/_part.html.erb"],
        )
        inner_child = inner_ctx.current_timer[:children].first
        expect(inner_child[:sql_timings].map { |s| s[:formatted_command_string] }).to eq(
          ["SELECT inner_sql"],
        )

        Process.clock_set(1.040)
      end

      expect(outer_ctx.render_stack).to be_empty
      expect(outer_timer[:children].map(&:name)).to eq(["Rendering: outer/index.html.erb"])
      outer_child = outer_timer[:children].first
      expect(outer_child[:sql_timings].map { |s| s[:formatted_command_string] }).to eq(
        ["SELECT outer_sql"],
      )
    end

    it "handles profiling toggling off and back on inside a nested render without silenceable fanout" do
      Process.clock_set(1.000)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer
      page = ctx.page_struct

      outer_payload = { identifier: "/app/views/x/_outer.html.erb" }
      inner_payload = { identifier: "/app/views/x/_inner.html.erb" }

      # Simulate older Rails calling start/finish directly even when measure is false
      Process.clock_set(1.010)
      subscriber.start(partial_event, "tx", outer_payload)

      ctx.measure = false
      Process.clock_set(1.015)
      subscriber.start(partial_event, "tx", inner_payload)
      ctx.measure = true
      Process.clock_set(1.020)
      timer.add_sql("SELECT inner_sql", 1.0, page)
      Process.clock_set(1.025)
      subscriber.finish(partial_event, "tx", inner_payload)

      Process.clock_set(1.030)
      subscriber.finish(partial_event, "tx", outer_payload)

      expect(ctx.render_stack).to be_empty
      expect(timer[:children].map(&:name)).to eq(["Rendering: x/_outer.html.erb"])
      expect(timer[:children].first[:sql_timings].size).to eq(1)
    end

    it "does not consume an unrelated outer mark on cross-context finish" do
      Process.clock_set(1.000)
      ctx_a = Rack::MiniProfiler.create_current
      timer_a = ctx_a.current_timer
      page_a = ctx_a.page_struct

      ctx_b = Rack::MiniProfiler.create_current
      Rack::MiniProfiler.current = ctx_a

      Process.clock_set(1.010)
      ActiveSupport::Notifications.instrument(
        template_event,
        identifier: "/app/views/a/outer.html.erb",
      ) do
        Process.clock_set(1.015)
        timer_a.add_sql("SELECT outer_sql", 1.0, page_a)

        Rack::MiniProfiler.current = ctx_b
        Process.clock_set(1.020)
        ActiveSupport::Notifications.instrument(
          partial_event,
          identifier: "/app/views/b/_inner.html.erb",
        ) do
          # Restore context A before inner finishes; Rails still delivers inner's finish.
          Rack::MiniProfiler.current = ctx_a
          Process.clock_set(1.025)
        end

        # Inner finish must not pop context A's outer mark or attribute inner to A.
        expect(ctx_a.render_stack.size).to eq(1)
        expect(timer_a[:children]).to be_empty

        Process.clock_set(1.040)
      end

      expect(ctx_a.render_stack).to be_empty
      expect(timer_a[:children].map(&:name)).to eq(["Rendering: a/outer.html.erb"])
      outer_node = timer_a[:children].first
      expect(outer_node[:duration_milliseconds]).to be_within(0.001).of(30.0)
      expect(outer_node[:sql_timings].map { |s| s[:formatted_command_string] }).to eq(
        ["SELECT outer_sql"],
      )
    end

    it "matches skipped marks by payload and keeps the render stack bounded on non-silenceable Rails" do
      Process.clock_set(1.000)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer

      outer_payload = { identifier: "/app/views/x/_outer.html.erb" }
      unrelated_payload = { identifier: "/app/views/other/_unrelated.html.erb" }

      Process.clock_set(1.010)
      subscriber.start(partial_event, "tx", outer_payload)

      # Repeated unprofiled nested renders must not leak skipped entries onto the stack.
      20.times do |i|
        ctx.measure = false
        inner_payload = { identifier: "/app/views/x/_skip_#{i}.html.erb" }
        subscriber.start(partial_event, "tx", inner_payload)
        expect(ctx.render_stack.size).to eq(2)
        # An unrelated cross-context finish must not pop either the skipped or outer mark.
        subscriber.finish(partial_event, "tx", unrelated_payload)
        expect(ctx.render_stack.size).to eq(2)
        ctx.measure = true if i.even?
        subscriber.finish(partial_event, "tx", inner_payload)
        expect(ctx.render_stack.size).to eq(1)
      end

      # Reusing the exact same payload object for an unprofiled inner render shadows the outer mark.
      ctx.measure = false
      subscriber.start(partial_event, "tx", outer_payload)
      ctx.measure = true
      subscriber.finish(partial_event, "tx", outer_payload)
      expect(ctx.render_stack.size).to eq(1)
      expect(timer[:children]).to be_empty

      Process.clock_set(1.030)
      subscriber.finish(partial_event, "tx", outer_payload)

      expect(ctx.render_stack).to be_empty
      expect(timer[:children].map(&:name)).to eq(["Rendering: x/_outer.html.erb"])
      expect(timer[:children].first[:duration_milliseconds]).to be_within(0.001).of(20.0)
    end

    it "supports ActiveSupport::Notifications.publish for render events" do
      Process.clock_set(1.020)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer

      ActiveSupport::Notifications.publish(
        partial_event,
        1.010,
        1.020,
        "tx",
        { identifier: "/app/views/x/_published.html.erb" },
      )

      expect(timer[:children].map(&:name)).to eq(["Rendering: x/_published.html.erb"])
    end

    it "handles profiling starting mid-render cleanly" do
      Rack::MiniProfiler.current = nil
      Process.clock_set(1.000)

      ActiveSupport::Notifications.instrument(
        partial_event,
        identifier: "/app/views/x/_start_mid.html.erb",
      ) do
        Rack::MiniProfiler.create_current
        Process.clock_set(1.010)
      end

      expect(Rack::MiniProfiler.current.current_timer[:children]).to be_empty
      expect(Rack::MiniProfiler.current.render_stack).to be_nil
    end

    it "falls back cleanly if an earlier entry before the start mark is removed mid-render" do
      Process.clock_set(1.000)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer
      page = ctx.page_struct

      Process.clock_set(1.005)
      old_sql = timer.add_sql("SELECT old", 1.0, page)
      old_custom = timer.add_custom("Redis", 1.0, page)
      old_child = timer.add_child("old_child")
      old_child.record_time(1.0)
      sink = Rack::MiniProfiler::TimerStruct::Request.createRoot("sink", page)

      Process.clock_set(1.010)
      ActiveSupport::Notifications.instrument(
        partial_event,
        identifier: "/app/views/x/_mutated.html.erb",
      ) do
        timer.move_sql(old_sql, sink)
        timer.move_custom("Redis", old_custom, sink)
        timer.move_child(old_child, sink)
        Process.clock_set(1.015)
        timer.add_sql("SELECT new_inside", 1.0, page)
        timer.add_custom("Redis", 0.5, page, commands: 4)
        inner_child = timer.add_child("new_child")
        Process.clock_set(1.018)
        inner_child.record_time(2.0)
        Process.clock_set(1.020)
      end

      node = timer[:children].first
      expect(node[:sql_timings].map { |s| s[:formatted_command_string] }).to eq(
        ["SELECT new_inside"],
      )
      expect(timer[:sql_timings]).to be_empty
      expect(node[:custom_timings]["Redis"].length).to eq(1)
      expect(node[:custom_timing_stats]["Redis"][:count]).to eq(4)
      expect(timer[:custom_timings]).to be_empty
      expect(node[:children].map(&:name)).to eq(["new_child"])
    end

    it "scales linearly in sibling partial count instead of quadratically" do
      Process.clock_set(1.000)
      ctx = Rack::MiniProfiler.create_current
      timer = ctx.current_timer
      page = ctx.page_struct

      # Pre-existing entries before sibling loop
      Process.clock_set(1.002)
      10.times { |i| timer.add_sql("SELECT pre_#{i}", 0.1, page) }

      should_move_calls = 0
      allow(Rack::MiniProfilerRails).to receive(:should_move?).and_wrap_original do |m, *args|
        should_move_calls += 1
        m.call(*args)
      end

      n = 50
      n.times do |i|
        base = 1.010 + i * 0.010
        Process.clock_set(base)
        ActiveSupport::Notifications.instrument(
          partial_event,
          identifier: "/app/views/x/_p_#{i}.html.erb",
        ) do
          Process.clock_set(base + 0.002)
          timer.add_sql("SELECT p_#{i}", 1.0, page)
          Process.clock_set(base + 0.005)
        end
      end

      # With O(N^2) scanning of 50 siblings + 10 pre-existing SQLs, should_move? would be called
      # (0+1+...+49) + 50*11 = 1775 times. With start marks, only the 1 SQL per partial is checked.
      expect(should_move_calls).to eq(n)
      expect(timer[:children].length).to eq(n)
      expect(timer[:sql_timings].length).to eq(10)
      expect(timer[:children].all? { |c| c[:sql_timings].length == 1 }).to eq(true)
    end
  end
end
