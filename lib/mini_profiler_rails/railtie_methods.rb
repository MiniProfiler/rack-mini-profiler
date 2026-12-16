# frozen_string_literal: true

module Rack::MiniProfilerRailsMethods
  def render_notification_handler(
    name,
    finish,
    start,
    name_as_description: false,
    children_start_index: 0,
    sql_start_index: 0,
    custom_start_indices: nil
  )
    return if !should_measure?

    description = name_as_description ? name : "Rendering: #{name}"
    current = Rack::MiniProfiler.current.current_timer
    node = current.add_child(description)
    duration = finish - start
    duration_ms = duration * 1000
    node.start -= duration
    node[:start_milliseconds] -= duration_ms
    node.record_time(duration_ms)

    node_id = node[:id]

    children_duration = 0
    children = current[:children]
    limit = children.length - 1
    i = children_start_index < 0 ? 0 : children_start_index
    if i < limit
      node_children = node[:children]
      write = i
      while i < limit
        child = children[i]
        if should_move?(child, node)
          children_duration += child[:duration_milliseconds]
          node_children << child
          child[:parent_timing_id] = node_id
          child.parent = node
          child.adjust_depth
        else
          children[write] = child if write != i
          write += 1
        end
        i += 1
      end

      if write < limit
        children[write] = node
        new_len = write + 1
        children.pop while children.length > new_len
        current[:has_children] = !children.empty?
        node[:has_children] = true
      end
    end
    node[:duration_without_children_milliseconds] = duration_ms - children_duration

    sql_timings = current[:sql_timings]
    sql_len = sql_timings.length
    i = sql_start_index < 0 ? 0 : sql_start_index
    if i < sql_len
      node_sql = node[:sql_timings]
      moved_sql_duration = 0
      write = i
      while i < sql_len
        sql = sql_timings[i]
        if should_move?(sql, node)
          moved_sql_duration += sql[:duration_milliseconds]
          node_sql << sql
          sql[:parent_timing_id] = node_id
          sql.parent = node
        else
          sql_timings[write] = sql if write != i
          write += 1
        end
        i += 1
      end

      if write < sql_len
        sql_timings.pop while sql_timings.length > write
        current[:has_sql_timings] = !sql_timings.empty?
        current[:sql_timings_duration_milliseconds] -= moved_sql_duration
        node[:has_sql_timings] = true
        node[:sql_timings_duration_milliseconds] += moved_sql_duration
      end
    end

    custom_timings = current[:custom_timings]
    unless custom_timings.empty?
      current_stats = current[:custom_timing_stats]
      node_custom_timings = node[:custom_timings]
      node_custom_stats = node[:custom_timing_stats]
      empty_types = nil

      custom_timings.each do |type, timings|
        len = timings.length
        i = custom_start_indices ? (custom_start_indices[type] || 0) : 0
        i = 0 if i < 0
        next if i >= len

        moved_count = 0
        moved_duration = 0.0
        dest_timings = nil
        write = i

        while i < len
          custom = timings[i]
          if should_move?(custom, node)
            dest_timings ||= (node_custom_timings[type] ||= [])
            dest_timings << custom
            custom[:parent_timing_id] = node_id
            custom.parent = node
            moved_count += custom[:commands] || 1
            moved_duration += custom[:duration_milliseconds]
          else
            timings[write] = custom if write != i
            write += 1
          end
          i += 1
        end

        next unless write < len

        timings.pop while timings.length > write

        if timings.empty?
          (empty_types ||= []) << type
        else
          stats = current_stats[type]
          stats[:count] -= moved_count
          stats[:duration] -= moved_duration
        end

        dest_stats = (node_custom_stats[type] ||= { count: 0, duration: 0.0 })
        dest_stats[:count] += moved_count
        dest_stats[:duration] += moved_duration
      end

      if empty_types
        empty_types.each do |type|
          custom_timings.delete(type)
          current_stats.delete(type)
        end
      end
    end
  end

  def should_measure?
    current = Rack::MiniProfiler.current
    current && current.measure
  end

  def should_move?(child, node)
    start = :start_milliseconds
    duration = :duration_milliseconds
    child[start] >= node[start] && child[start] + child[duration] <= node[start] + node[duration]
  end

  def get_webpacker_assets_path
    if defined?(Webpacker) && Webpacker.try(:config)&.config_path&.exist?
      Webpacker.config.public_output_path.to_s.gsub(Webpacker.config.public_path.to_s, "")
    end
  end

  extend self
end
