# frozen_string_literal: true

require "fileutils"
require_relative "./railtie_methods"
require_relative "../mini_profiler/cache_timings"

module Rack::MiniProfilerRails
  extend Rack::MiniProfilerRailsMethods

  # call direct if needed to do a defer init
  def self.initialize!(app)
    if defined?(@already_initialized) && @already_initialized
      raise "MiniProfilerRails initialized twice. Set `require: false' for rack-mini-profiler in your Gemfile"
    end

    c = Rack::MiniProfiler.config

    # By default, only show the MiniProfiler in development mode.
    # To use the MiniProfiler in production, call Rack::MiniProfiler.authorize_request
    # from a hook in your ApplicationController
    #
    # Example:
    #   before_action { Rack::MiniProfiler.authorize_request if current_user.is_admin? }
    #
    # NOTE: this must be set here with = and not ||=
    #  The out of the box default is "true"
    c.pre_authorize_cb = lambda { |env| !Rails.env.test? }

    c.skip_paths ||= []

    if serves_static_assets?(app)
      c.skip_paths << app.config.assets.prefix
      wp_assets_path = get_webpacker_assets_path()
      c.skip_paths << wp_assets_path if wp_assets_path
    end

    c.authorization_mode = :allow_authorized unless Rails.env.local?

    c.logger = Rails.logger if Rails.logger

    # The file store is just so much less flaky
    # If the user has not changed from the default memory store then switch to the file store, otherwise keep what the user set
    if c.storage == Rack::MiniProfiler::MemoryStore && c.storage_options.nil?
      base_path =
        begin
          Rails.application.config.paths["tmp"].first
        rescue StandardError
          "#{Rails.root}/tmp"
        end
      tmp = base_path + "/miniprofiler"

      c.storage_options = { path: tmp }
      c.storage = Rack::MiniProfiler::FileStore
    end

    # Quiet the SQL stack traces
    c.backtrace_remove = Rails.root.to_s + "/"
    c.backtrace_includes = [%r{\A/?(app|config|lib|test)}]
    c.skip_schema_queries = Rails.env.local?

    # Install the Middleware
    app.middleware.insert(0, Rack::MiniProfiler)

    if ::Rack::MiniProfiler.patch_rails?
      # Attach to various Rails methods
      ActiveSupport.on_load(:action_controller) do
        ::Rack::MiniProfiler.profile_method(ActionController::Base, :process) do |action|
          "Executing action: #{action}"
        end
      end

      ActiveSupport.on_load(:action_view) do
        ::Rack::MiniProfiler.profile_method(ActionView::Template, :render) do |x, y|
          "Rendering: #{@virtual_path}"
        end
      end
    else
      subscribe("start_processing.action_controller") do |name, start, finish, id, payload|
        next if !should_measure?

        current = Rack::MiniProfiler.current
        controller_name = payload[:controller].sub(/Controller\z/, "").downcase
        description = "Executing: #{controller_name}##{payload[:action]}"
        Thread.current[get_key(payload)] = current.current_timer
        Rack::MiniProfiler.current.current_timer = current.current_timer.add_child(description)
      end

      subscribe("process_action.action_controller") do |name, start, finish, id, payload|
        next if !should_measure?

        key = get_key(payload)
        parent_timer = Thread.current[key]
        next if !parent_timer

        Thread.current[key] = nil
        Rack::MiniProfiler.current.current_timer.record_time
        Rack::MiniProfiler.current.current_timer = parent_timer
      end

      render_subscriber = RenderSubscriber.new
      subscribe("render_partial.action_view", render_subscriber)
      subscribe("render_template.action_view", render_subscriber)

      if Rack::MiniProfiler.subscribe_sql_active_record
        # we don't want to subscribe if we've already patched a DB driver
        # otherwise we would end up with 2 records for every query
        subscribe("sql.active_record") do |name, start, finish, id, payload|
          next if !should_measure?
          next if payload[:name] =~ /SCHEMA/ && Rack::MiniProfiler.config.skip_schema_queries

          connection = payload[:connection]
          local = connection.respond_to?(:adapter_name) && connection.adapter_name == "SQLite"
          Rack::MiniProfiler.record_sql(
            payload[:sql],
            (finish - start) * 1000,
            Rack::MiniProfiler.binds_to_params(payload[:binds]),
            payload[:cached],
            round_trips: local ? 0 : 1,
          )
        end

        subscribe("instantiation.active_record") do |name, start, finish, id, payload|
          next if !should_measure?

          Rack::MiniProfiler.report_reader_duration(
            (finish - start) * 1000,
            payload[:record_count],
            payload[:class_name],
          )
        end
      end
    end

    Rack::MiniProfiler::CacheTimings::EVENTS.each do |event|
      subscribe(event) do |name, start, finish, id, payload|
        Rack::MiniProfiler::CacheTimings.record((finish - start) * 1000, payload)
      end
    end
    @already_initialized = true
  end

  def self.create_engine
    return if defined?(Rack::MiniProfilerRails::Engine)
    klass =
      Class.new(::Rails::Engine) do
        engine_name "rack-mini-profiler"
        config.assets.paths << File.expand_path("../../html", __FILE__)
        config.assets.precompile << "rack-mini-profiler.js"
        config.assets.precompile << "rack-mini-profiler.css"
      end
    Rack::MiniProfilerRails.const_set("Engine", klass)
  end

  class Subscriber
    def initialize(blk)
      @blk = blk
    end

    def call(name, start, finish, id, payload)
      @blk.call(name, start, finish, id, payload)
    end

    def silenced?(_name)
      !(Rack::MiniProfiler.current&.measure)
    end
  end

  class TimedSubscriber < Subscriber
    def call(name, start, finish, id, payload)
      @blk.call(name, start.to_f, finish.to_f, id, payload)
    end
  end

  # Evented subscriber for ActionView render notifications. Captures the current
  # timer's array lengths at render start so render_notification_handler only
  # scans entries appended during the render instead of all prior siblings.
  # The render stack lives on Rack::MiniProfiler::Context so abandoned marks
  # (e.g. if another subscriber raises before our finish runs) cannot outlive
  # the profiled request on a pooled thread.
  class RenderSubscriber
    SkippedMark = Struct.new(:payload)
    private_constant :SkippedMark

    RenderMark =
      Struct.new(
        :payload,
        :start_time,
        :timer,
        :children_mark,
        :prev_child,
        :sql_mark,
        :prev_sql,
        :custom_marks,
      )
    private_constant :RenderMark

    def silenced?(_name)
      !(Rack::MiniProfiler.current&.measure)
    end

    def start(_name, _id, payload)
      current = Rack::MiniProfiler.current
      unless current && current.measure && (timer = current.current_timer)
        stack = current&.render_stack
        stack << SkippedMark.new(payload) if stack && !stack.empty?
        return
      end

      children = timer[:children]
      children_mark = children.length
      prev_child = children_mark > 0 ? children[children_mark - 1] : nil

      sql_timings = timer[:sql_timings]
      sql_mark = sql_timings.length
      prev_sql = sql_mark > 0 ? sql_timings[sql_mark - 1] : nil

      custom_timings = timer[:custom_timings]
      custom_marks =
        if custom_timings.empty?
          nil
        else
          marks = {}
          custom_timings.each { |type, timings| marks[type] = [timings.length, timings[-1]] }
          marks
        end

      mark =
        RenderMark.new(
          payload,
          Process.clock_gettime(Process::CLOCK_MONOTONIC),
          timer,
          children_mark,
          prev_child,
          sql_mark,
          prev_sql,
          custom_marks,
        )
      (current.render_stack ||= []) << mark
    end

    def finish(_name, _id, payload)
      current = Rack::MiniProfiler.current
      return unless current

      stack = current.render_stack
      return if stack.nil? || stack.empty?

      mark = pop_mark(stack, payload)
      return if mark.nil? || SkippedMark === mark

      return unless current.measure && (timer = current.current_timer)

      finish_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)

      if timer.equal?(mark.timer)
        children_mark = mark.children_mark
        if children_mark > 0 &&
             (
               children_mark > timer[:children].length ||
                 !timer[:children][children_mark - 1].equal?(mark.prev_child)
             )
          children_mark = 0
        end

        sql_mark = mark.sql_mark
        if sql_mark > 0 &&
             (
               sql_mark > timer[:sql_timings].length ||
                 !timer[:sql_timings][sql_mark - 1].equal?(mark.prev_sql)
             )
          sql_mark = 0
        end

        custom_marks = mark.custom_marks
        if custom_marks
          current_custom = timer[:custom_timings]
          custom_marks.each do |type, entry|
            timings = current_custom[type]
            len, prev = entry
            custom_marks[type] = (
              if timings && len > 0 && len <= timings.length && timings[len - 1].equal?(prev)
                len
              else
                0
              end
            )
          end
        end
      else
        children_mark = 0
        sql_mark = 0
        custom_marks = nil
      end

      Rack::MiniProfilerRails.render_notification_handler(
        Rack::MiniProfilerRails.shorten_identifier(payload[:identifier]),
        finish_time,
        mark.start_time,
        children_start_index: children_mark,
        sql_start_index: sql_mark,
        custom_start_indices: custom_marks,
      )
    end

    def publish(_name, start, finish, _id, payload)
      return unless Rack::MiniProfilerRails.should_measure?

      Rack::MiniProfilerRails.render_notification_handler(
        Rack::MiniProfilerRails.shorten_identifier(payload[:identifier]),
        finish.to_f,
        start.to_f,
      )
    end

    private

    def pop_mark(stack, payload)
      top = stack[-1]
      return stack.pop if top.payload.equal?(payload)

      idx = stack.rindex { |entry| entry.payload.equal?(payload) }
      return nil unless idx

      mark = stack.delete_at(idx)
      # Out-of-order finish may shift indices before remaining renders' marks.
      unless SkippedMark === mark
        stack.each { |entry| entry.timer = nil unless SkippedMark === entry }
      end
      mark
    end
  end

  def self.subscribe(event, subscriber = nil, &blk)
    if subscriber
      ActiveSupport::Notifications.subscribe(event, subscriber)
    elsif ActiveSupport::Notifications.respond_to?(:monotonic_subscribe)
      ActiveSupport::Notifications.monotonic_subscribe(event, Subscriber.new(blk))
    else
      ActiveSupport::Notifications.subscribe(event, TimedSubscriber.new(blk))
    end
  end

  def self.get_key(payload)
    :"mini_profiler_parent_timer_#{payload[:controller]}_#{payload[:action]}"
  end

  def self.shorten_identifier(identifier)
    identifier.split("/").last(2).join("/")
  end

  def self.serves_static_assets?(app)
    config = app.config

    return false if !config.respond_to?(:assets) || !config.assets.respond_to?(:prefix)

    if ::Rails.version >= "5.1.0"
      ::Rails.configuration.public_file_server.enabled ||
        ::Rails.configuration.assets.unknown_asset_fallback
    elsif ::Rails.version >= "5.0.0"
      ::Rails.configuration.public_file_server.enabled
    elsif ::Rails.version >= "4.2.0"
      ::Rails.configuration.serve_static_files
    else
      ::Rails.configuration.serve_static_assets
    end
  end

  class Railtie < ::Rails::Railtie
    initializer "rack_mini_profiler.configure_rails_initialization" do |app|
      Rack::MiniProfilerRails.initialize!(app)
    end

    # Suppress compression when Rack::Deflater is lower in the middleware
    # stack than Rack::MiniProfiler
    config.after_initialize do |app|
      middlewares = app.middleware.middlewares
      if Rack::MiniProfiler.config.suppress_encoding.nil? && middlewares.include?(Rack::Deflater) &&
           middlewares.include?(Rack::MiniProfiler) &&
           middlewares.index(Rack::Deflater) > middlewares.index(Rack::MiniProfiler)
        Rack::MiniProfiler.config.suppress_encoding = true
      end
    end
  end
end
