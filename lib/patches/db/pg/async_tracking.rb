# frozen_string_literal: true

class SqlPatches
  module PgAsyncTracking
    MAX_PENDING = 10_000
    MAX_PREPARED = 1_000
    PIPELINE_WAIT = "PostgreSQL pipeline wait"

    # A nil entry represents an unprofiled command. A nil queue means that a
    # native operation may have consumed results we could not see; don't attach
    # anything until the connection leaves pipeline mode or is reset.
    State = Struct.new(:pipeline, :pending, :result_seen, :batch_page_ids)
    Command = Struct.new(:record, :context, :backtrace, :operation, :name, :sql)
    UNPROFILED_SQL = Command.new(nil, nil, nil, :send_sql).freeze

    METHODS = {
      send_sql: %i[send_query send_query_params],
      send_prepared: %i[send_query_prepared],
      send_prepare: %i[send_prepare],
      send_close: %i[send_close_prepared],
      send_other: %i[send_describe_prepared send_describe_portal send_close_portal],
      read_one: %i[get_result async_get_result sync_get_result],
      read_last: %i[get_last_result async_get_last_result sync_get_last_result],
      wait: %i[block],
      prepare: %i[prepare async_prepare sync_prepare],
      close_prepared: %i[close_prepared async_close_prepared sync_close_prepared],
      enter_pipeline: %i[enter_pipeline_mode],
      exit_pipeline: %i[exit_pipeline_mode],
      reset: %i[reset async_reset sync_reset reset_start finish close],
      # The native implementations can discard/read results without calling the
      # public result readers, even if the new command fails to send.
      discard: %i[
        discard_results
        exec_prepared
        async_exec_prepared
        sync_exec_prepared
        describe_prepared
        async_describe_prepared
        sync_describe_prepared
        describe_portal
        async_describe_portal
        sync_describe_portal
        close_portal
        async_close_portal
        sync_close_portal
      ],
      # These calls also replace the unnamed prepared statement.
      discard_unnamed: %i[
        exec
        query
        async_exec
        async_query
        sync_exec
        exec_params
        async_exec_params
        sync_exec_params
        set_client_encoding
        async_set_client_encoding
        sync_set_client_encoding
        client_encoding=
      ],
    }.freeze
    private_constant :METHODS, :State, :Command, :UNPROFILED_SQL

    def self.install(klass, prepend:)
      patch = prepend ? Module.new : klass
      METHODS.each do |operation, names|
        names.each do |name|
          next unless klass.public_method_defined?(name)

          original = :"#{name}_without_async_profiling"
          unless prepend
            next unless alias_unprepended_method(klass, original, name)
            klass.send(:private, original)
          end
          define_driver_wrapper(patch, name, operation, original, prepend)
        end
      end
      klass.prepend(patch) if prepend
    end

    def self.alias_unprepended_method(klass, alias_name, name)
      # A prepended method will still be called before the class method. If
      # the class also aliases it, its super call re-enters the wrapper.
      prepended = klass.ancestors.take_while { |ancestor| ancestor != klass }
      method = klass.instance_method(name)
      method = method.super_method while method && prepended.include?(method.owner)
      klass.define_method(alias_name, method) if method
    end

    def self.define_driver_wrapper(patch, name, operation, original, prepend)
      direct_call = !prepend && original.match?(/\A[a-z_][a-zA-Z0-9_]*\z/)
      forward_call =
        if prepend
          "super(...)"
        elsif direct_call
          "#{original}(...)"
        else
          "__send__(#{original.inspect}, ...)"
        end

      io_guard =
        if operation == :wait
          "return #{forward_call} if @miniprofiler_pg_io || frozen? || !@miniprofiler_pg_async"
        else
          fast_condition =
            case operation
            when :read_one, :read_last, :discard
              "frozen? || !@miniprofiler_pg_async"
            when :discard_unnamed
              "frozen? || (!@miniprofiler_pg_async && !@prepare_map&.key?(\"\"))"
            when :send_sql
              "frozen? || (!@miniprofiler_pg_async && !@prepare_map&.key?(\"\") && " \
                "!::SqlPatches::PgAsyncTracking.measuring_context)"
            when :send_prepared, :send_other
              "frozen? || (!@miniprofiler_pg_async && !::SqlPatches::PgAsyncTracking.measuring_context)"
            else
              "frozen?"
            end

          if name == :sync_get_result
            <<~RUBY
              if (io = @miniprofiler_pg_io)
                # pg's Ruby get_result normally delegates once to sync_get_result.
                # Other nested calls can send or consume results out of order.
                @miniprofiler_pg_io = io == :delegating ? :reading : :reentered unless frozen?
                return #{forward_call}
              end
              return #{forward_call} if #{fast_condition}
            RUBY
          elsif operation == :discard_unnamed
            <<~RUBY
              if @miniprofiler_pg_io
                @miniprofiler_pg_io = :reentered unless frozen?
                return #{forward_call}
              end
              return #{forward_call} if frozen?
              if !block_given? && !@miniprofiler_pg_async && !@prepare_map&.key?("")
                begin
                  return #{forward_call}
                ensure
                  @prepare_map.delete("") if @prepare_map && !frozen?
                end
              end
            RUBY
          elsif operation == :send_sql
            <<~RUBY
              if @miniprofiler_pg_io
                @miniprofiler_pg_io = :reentered unless frozen?
                return #{forward_call}
              end
              if #{fast_condition}
                begin
                  return #{forward_call}
                ensure
                  @prepare_map.delete("") if @prepare_map && !frozen?
                end
              end
            RUBY
          else
            <<~RUBY
              if @miniprofiler_pg_io
                @miniprofiler_pg_io = :reentered unless frozen?
                return #{forward_call}
              end
              return #{forward_call} if #{fast_condition}
            RUBY
          end
        end

      invoke_with_block =
        if prepend
          "super(*args, **kwargs, &driver_block)"
        elsif direct_call
          "#{original}(*args, **kwargs, &driver_block)"
        else
          "__send__(#{original.inspect}, *args, **kwargs, &driver_block)"
        end

      slow_body =
        case operation
        when :read_one, :read_last
          <<~RUBY
            if block_given?
              args, kwargs, block = ::SqlPatches::PgAsyncTracking.capture_args(...)
              ::SqlPatches::PgAsyncTracking.instrument(
                self,
                #{name.inspect},
                #{operation.inspect},
                args,
                block,
              ) { |driver_block = block| #{invoke_with_block} }
            else
              ::SqlPatches::PgAsyncTracking.instrument(
                self,
                #{name.inspect},
                #{operation.inspect},
                nil,
                nil,
              ) { #{forward_call} }
            end
          RUBY
        when :prepare, :close_prepared
          <<~RUBY
            if block_given?
              args, kwargs, block = ::SqlPatches::PgAsyncTracking.capture_args(...)
              ::SqlPatches::PgAsyncTracking.instrument(
                self,
                #{name.inspect},
                #{operation.inspect},
                args,
                block,
              ) { |driver_block = block| #{invoke_with_block} }
            else
              ::SqlPatches::PgAsyncTracking.instrument(
                self,
                #{name.inspect},
                #{operation.inspect},
                ::SqlPatches::PgAsyncTracking.positional_args(...),
                nil,
              ) { #{forward_call} }
            end
          RUBY
        when :send_sql, :send_prepared, :send_prepare, :send_close
          <<~RUBY
            ::SqlPatches::PgAsyncTracking.instrument(
              self,
              #{name.inspect},
              #{operation.inspect},
              ::SqlPatches::PgAsyncTracking.positional_args(...),
              nil,
            ) { #{forward_call} }
          RUBY
        else
          <<~RUBY
            ::SqlPatches::PgAsyncTracking.instrument(
              self,
              #{name.inspect},
              #{operation.inspect},
              nil,
              nil,
            ) { #{forward_call} }
          RUBY
        end

      # Define regular methods instead of closures so the fast path forwards
      # arguments without allocating and remains shareable across Ractors.
      patch.module_eval(<<~RUBY, __FILE__, __LINE__ + 1)
        # frozen_string_literal: true
        def #{name}(...)
          #{io_guard}
          #{slow_body}
        end
      RUBY
    end
    private_class_method :define_driver_wrapper

    def self.positional_args(*args, **, &)
      args
    end

    def self.capture_args(*args, **kwargs, &block)
      [args, kwargs, block]
    end

    def self.instrument(connection, name, operation, args, block, &driver)
      case operation
      when :send_sql, :send_prepared, :send_prepare, :send_close, :send_other
        send_command(connection, operation, args, &driver)
      when :read_one, :read_last
        read(connection, name, operation == :read_last, block, &driver)
      when :wait
        wait(connection, &driver)
      when :prepare, :close_prepared
        change_prepared(connection, operation, args, block, &driver)
      when :enter_pipeline
        current = detect_pipeline(connection)
        result = yield
        set_state(connection, State.new(true, [])) unless current&.pipeline
        result
      when :exit_pipeline
        result = yield
        set_state(connection, nil) if state(connection)&.pipeline
        result
      when :reset
        set_state(connection, nil) if state(connection)
        forget_prepared(connection)
        yield
      when :discard, :discard_unnamed
        # Calls such as exec_params use the native send and read APIs directly.
        # If they are interrupted, they can leave a command even in a pipeline
        # with no previously tracked sends. discard_results itself never sends.
        current = state(connection)
        current.batch_page_ids = nil if current
        forget_pending(connection, current, force: name != :discard_results)
        remove_prepared(connection, "") if operation == :discard_unnamed
        yield
      end
    end

    def self.send_command(connection, operation, args)
      context = measuring_context
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC) if context &&
        operation != :send_other && operation != :send_close
      completed = false
      connection.instance_variable_set(:@miniprofiler_pg_io, :sending)
      begin
        result = yield
      rescue ::PG::UnableToSend
        # pg raises UnableToSend when PQsend* rejects the command. Its later
        # flush errors use a different exception. The existing queue is intact
        # unless another driver method ran during the send.
        completed = true
        raise
      ensure
        uncertain = finish_io(connection)
      end
      if uncertain
        completed = true
        return result
      end

      current = detect_pipeline(connection)
      pipeline = current&.pipeline
      remove_prepared(connection, "") if !pipeline && operation == :send_sql
      name = sql_string(args[0]) unless operation == :send_sql || operation == :send_other
      sql =
        case operation
        when :send_sql
          sql_string(args[0]) if start
        when :send_prepare
          sql_string(args[1])
        when :send_prepared
          mapped_sql(connection, name) if start && name
        end
      recording = start && sql && context.equal?(measuring_context)
      if !pipeline || current.pending
        # Reserve the slot before bind inspection: application-provided bind
        # accessors can run another command on the connection.
        if recording || operation == :send_prepare || operation == :send_close
          command = Command.new(nil, nil, nil, operation, name, operation == :send_sql ? nil : sql)
        end
        enqueue(
          connection,
          current,
          command || (UNPROFILED_SQL if pipeline && operation == :send_sql),
        )
      end
      completed = true

      if recording
        binds = args[1] if operation == :send_sql || operation == :send_prepared
        # Capture the batch before bind inspection can send or drain commands.
        # A sync marker alone does not end a logical round trip.
        batch = current.batch_page_ids ||= {} if pipeline
        record = record_sent_sql(context, sql, SqlPatches.elapsed_time(start), binds, batch)
        if record && command
          command.record = record
          command.context = context
          if !pipeline && !context.skip_backtrace && !record[:stack_trace_snippet]
            command.backtrace = caller_locations
          end
        end
      end
      result
    ensure
      # A send can be interrupted after libpq has queued it but before it has
      # finished flushing. Its position in the pipeline is then uncertain.
      unless completed
        forget_pending(connection, state(connection), force: true)
        case operation
        when :send_prepare, :send_close
          forget_prepared(connection, sql_string(args[0]))
        when :send_sql
          remove_prepared(connection, "")
        end
      end
    end

    def self.sql_string(value)
      # pg also accepts objects coercible via to_str. Don't invoke application
      # code again or ask ERB to coerce such an object after a successful send.
      return unless String === value
      String.new(value).freeze
    end

    def self.record_sent_sql(context, sql, elapsed_ms, binds, batch)
      params = ::Rack::MiniProfiler.binds_to_params(binds)
      return unless context.equal?(measuring_context)
      return ::Rack::MiniProfiler.record_sql(sql, elapsed_ms, params) unless batch

      page_id = context.page_struct[:id]
      record =
        ::Rack::MiniProfiler.record_sql(
          sql,
          elapsed_ms,
          params,
          round_trips: batch[page_id] ? 0 : 1,
        )
      if record
        record[:pipelined] = true
        batch[page_id] = true
      end
      record
    rescue StandardError
      # Optional bind inspection or SQL formatting must not turn a successful
      # send into an application exception. Keep the command boundary anyway.
      nil
    end

    def self.enqueue(connection, current, command)
      if current&.pipeline
        if current.pending.length >= MAX_PENDING
          forget_pending(connection, current, force: true)
        else
          current.pending << command
        end
      elsif command
        # Outside pipeline mode libpq accepts only one command at a time.
        set_state(connection, State.new(false, [command]))
      elsif current
        set_state(connection, nil)
      end
    end

    def self.read(connection, name, last, block)
      current = state(connection)
      current.batch_page_ids = nil
      context = measuring_context
      # Even an empty tracked pipeline needs the guard: a wrapper can issue
      # and consume a command during this read, before profiling starts.
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC) if context
      connection.instance_variable_set(
        :@miniprofiler_pg_io,
        last || name == :sync_get_result ? :reading : :delegating,
      )
      observed = false
      if block
        driver_block =
          proc do |result|
            observed = true
            finish_read(connection, current, result, last, context, start)
            block.call(result)
          end
      end

      begin
        result = yield(driver_block)
      rescue ::PG::Error => error
        # get_last_result checks the result after draining the command. An
        # error with that result has consumed the same boundary as success.
        if last && !observed && error.result && error.connection.equal?(connection)
          observed = true
          finish_read(connection, current, error.result, last, context, start)
        end
        raise
      else
        unless observed
          observed = true
          finish_read(connection, current, result, last, context, start)
        end
        result
      ensure
        forget_pending(connection, current) unless observed || finish_io(connection)
      end
    end

    def self.finish_read(connection, current, result, last, context, start)
      unless finish_io(connection)
        received(connection, current, result, last, context, elapsed_time(start))
      end
    end

    def self.finish_io(connection)
      return true if connection.frozen?
      reentered = connection.instance_variable_get(:@miniprofiler_pg_io) == :reentered
      connection.instance_variable_set(:@miniprofiler_pg_io, nil)
      invalidate_after_reentry(connection) if reentered
      reentered
    end

    def self.wait(connection)
      current = state(connection)
      current.batch_page_ids = nil
      # A get_result call takes the fast path for its internal block and
      # sync_get_result calls. An explicit block is timed on its own here.
      context = measuring_context
      return yield unless context

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      command = current.pending&.first
      first_fetch = !current.result_seen
      result = yield
      if current.equal?(state(connection))
        record_wait(current.pipeline, command, first_fetch, context, elapsed_time(started))
      end
      result
    end

    def self.elapsed_time(start)
      SqlPatches.elapsed_time(start) if start
    end

    def self.received(connection, current, result, last, context, elapsed_ms)
      return unless current.equal?(state(connection))

      command = current.pending&.first
      first_fetch = !current.result_seen
      if current.pending && !current.pending.empty?
        if result
          status = result.result_status
          # A Sync takes no slot in the queue. Its result can precede the
          # next command's result without an intervening nil.
          unless defined?(::PG::PGRES_PIPELINE_SYNC) && status == ::PG::PGRES_PIPELINE_SYNC
            current.result_seen = true
            # get_last_result normally drains the terminating nil, but
            # returns early for COPY, which still has a final result.
            advance(connection, current) if last && !copy_result?(status)
            if command
              label = handle_command_result(connection, command, result, status) if first_fetch
              attach_result(command, result, context, label)
            end
          end
        elsif !current.pipeline || current.result_seen
          advance(connection, current)
        end
      end

      record_wait(current.pipeline, command, first_fetch, context, elapsed_ms)
    rescue StandardError
      # When we can't inspect a result, don't guess where the pipeline is or
      # conceal the driver result/exception with a profiling exception.
      forget_pending(connection, current, force: true)
    end

    def self.advance(connection, current)
      current.result_seen = false
      current.pending.shift
      set_state(connection, nil) unless current.pipeline
    end

    def self.attach_result(command, result, context, label)
      return unless record_in_context?(command, context)
      command.record.update_query(label) if label && label != command.sql
      return if result.frozen?
      result.instance_variable_set(:@miniprofiler_sql_id, command.record)
      result.instance_variable_set(:@miniprofiler_pg_context, context)
    rescue StandardError
      # SQL relabeling and result annotations are optional.
      nil
    end

    def self.handle_command_result(connection, command, result, status)
      aborted = defined?(::PG::PGRES_PIPELINE_ABORTED) && status == ::PG::PGRES_PIPELINE_ABORTED
      case command.operation
      when :send_sql
        remove_prepared(connection, "") unless aborted
      when :send_prepare
        if status == ::PG::PGRES_COMMAND_OK
          store_prepared(connection, command.name, command.sql)
        elsif !aborted && (command.name.nil? || command.name.empty?)
          forget_prepared(connection, command.name)
        end
      when :send_close
        forget_prepared(connection, command.name) if status == ::PG::PGRES_COMMAND_OK
      when :send_prepared
        # SQL such as DEALLOCATE can bypass the profiler's prepare wrappers.
        if status == ::PG::PGRES_FATAL_ERROR &&
             result.error_field(::PG::PG_DIAG_SQLSTATE) == "26000"
          remove_prepared(connection, command.name)
        end
        return mapped_sql(connection, command.name) if command.record
      end
      nil
    end

    def self.record_wait(pipeline, command, first_fetch, context, elapsed_ms)
      return unless context && elapsed_ms&.positive? && context.equal?(measuring_context)

      if pipeline
        # The server can flush several commands' replies at once. The client
        # wait is real, but it can't be attributed to an individual statement.
        context.current_timer&.add_custom(PIPELINE_WAIT, elapsed_ms, context.page_struct)
      elsif command && record_in_context?(command, context)
        command.record.add_wait_duration(
          elapsed_ms,
          first_fetch: first_fetch,
          backtrace: command.backtrace,
          full_backtrace: context.full_backtrace,
        )
        command.backtrace = nil if command.record[:stack_trace_snippet]
      end
    rescue StandardError
      # Timing is consumed after the native read; preserve its outcome even
      # when profiling data or a backtrace filter cannot be processed.
      nil
    end

    def self.change_prepared(connection, operation, args, block)
      current = detect_pipeline(connection)
      current.batch_page_ids = nil if current
      forget_pending(connection, current, force: true)
      return yield(block) if current&.pipeline

      name = sql_string(args[0])
      sql = sql_string(args[1]) if operation == :prepare
      # An attempted unnamed Parse can destroy the old one even on error.
      forget_prepared(connection, name) if operation == :prepare && (name.nil? || name.empty?)
      update =
        proc do |result|
          if result.respond_to?(:result_status) && result.result_status == ::PG::PGRES_COMMAND_OK
            if operation == :prepare
              store_prepared(connection, name, sql)
            else
              forget_prepared(connection, name)
            end
          end
        end
      observed = false
      if block
        driver_block =
          proc do |result|
            observed = true
            update.call(result) unless finish_io(connection)
            block.call(result)
          end
      end

      connection.instance_variable_set(:@miniprofiler_pg_io, :preparing)
      begin
        result = yield(driver_block)
      ensure
        uncertain = finish_io(connection) unless observed
      end
      update.call(result) unless observed || uncertain
      result
    end

    def self.mapped_sql(connection, name)
      connection.instance_variable_get(:@prepare_map)&.[](name) || name
    end

    def self.store_prepared(connection, name, sql)
      return if connection.frozen?
      return forget_prepared(connection, name) unless name && sql

      map =
        connection.instance_variable_get(:@prepare_map) ||
          connection.instance_variable_set(:@prepare_map, {})
      map.shift if map.length >= MAX_PREPARED && !map.key?(name)
      map[name] = sql
    end

    def self.forget_prepared(connection, name = nil)
      if name
        remove_prepared(connection, name)
      else
        # A driver-accepted object coercible via to_str may name any statement.
        connection.instance_variable_get(:@prepare_map)&.clear
      end
    end

    def self.remove_prepared(connection, name)
      connection.instance_variable_get(:@prepare_map)&.delete(name)
    end

    def self.forget_pending(connection, current, force: false)
      return unless current && current.equal?(state(connection))
      if current.pipeline
        return if !force && current.pending&.empty?
        current.pending = nil
        forget_prepared(connection)
      else
        command = current.pending.first
        if !current.result_seen && command &&
             (command.operation == :send_prepare || command.operation == :send_close)
          forget_prepared(connection, command.name)
        end
        set_state(connection, nil)
      end
    end

    def self.report_reader_duration(result, elapsed_ms)
      context = result.instance_variable_get(:@miniprofiler_pg_context)
      return if context && !context.equal?(measuring_context)
      result.instance_variable_get(:@miniprofiler_sql_id).report_reader_duration(elapsed_ms)
    end

    def self.state(connection)
      connection.instance_variable_get(:@miniprofiler_pg_async)
    end

    def self.set_state(connection, state)
      connection.instance_variable_set(:@miniprofiler_pg_async, state) unless connection.frozen?
    end

    def self.measuring_context
      context = ::Rack::MiniProfiler.current
      context if context&.measure
    end

    def self.record_in_context?(command, context)
      command.record && context.equal?(command.context) && context.equal?(measuring_context)
    end

    def self.invalidate_after_reentry(connection)
      forget_prepared(connection)
      # The nested operation may itself have drained, reset, entered or left
      # a pipeline. If libpq is still pipelining, only the mode is known.
      set_state(connection, pipelining?(connection) ? State.new(true) : nil)
    end

    def self.detect_pipeline(connection)
      current = state(connection)
      return current if current&.pipeline || !pipelining?(connection)

      # The patch may be installed on an active connection. Until the next
      # successful exit, there may be commands that went through no wrapper.
      forget_prepared(connection)
      set_state(connection, State.new(true))
    end

    def self.pipelining?(connection)
      defined?(::PG::PQ_PIPELINE_OFF) && connection.respond_to?(:pipeline_status) &&
        connection.pipeline_status != ::PG::PQ_PIPELINE_OFF
    rescue ::PG::ConnectionBad
      # The native operation still owns the error for a closed connection.
      false
    end

    def self.copy_result?(status)
      status == ::PG::PGRES_COPY_IN || status == ::PG::PGRES_COPY_OUT ||
        status == ::PG::PGRES_COPY_BOTH
    end
  end
end
