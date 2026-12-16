# frozen_string_literal: true

module Rack
  class MiniProfiler
    module ProfilingMethods
      SIMPLE_METHOD_NAME_RE = /\A[a-zA-Z_][a-zA-Z0-9_]*[?!]?\z/
      PUNCTUATED_METHOD_NAME_RE = /\A([a-zA-Z_][a-zA-Z0-9_]*)([?!])\z/
      HELPER_MUTEX = Mutex.new
      LABEL_HELPERS = ObjectSpace::WeakKeyMap.new
      private_constant :SIMPLE_METHOD_NAME_RE,
                       :PUNCTUATED_METHOD_NAME_RE,
                       :HELPER_MUTEX,
                       :LABEL_HELPERS

      @helper_seq = 0
      class << self
        def unique_helper_name(klass, prefix)
          loop do
            id = HELPER_MUTEX.synchronize { @helper_seq += 1 }
            candidate = :"#{prefix}#{id}"
            unless klass.method_defined?(candidate) || klass.private_method_defined?(candidate)
              return candidate
            end
          end
        end

        def register_label_helper(klass, with_profiling, name_helper)
          HELPER_MUTEX.synchronize { (LABEL_HELPERS[klass] ||= {})[with_profiling] = name_helper }
        end

        def unregister_label_helper(klass, with_profiling)
          HELPER_MUTEX.synchronize do
            helpers = LABEL_HELPERS[klass]
            return nil unless helpers

            helper = helpers.delete(with_profiling)
            LABEL_HELPERS.delete(klass) if helpers.empty?
            helper
          end
        end
      end

      # A local query or a continuation of a pipelined batch adds no client exchange.
      def record_sql(query, elapsed_ms, params = nil, cached = nil, round_trips: 1)
        return unless current && current.current_timer
        c = current
        c.current_timer.add_sql(
          redact_sql_queries? ? nil : query,
          elapsed_ms,
          c.page_struct,
          redact_sql_queries? ? nil : params,
          c.skip_backtrace,
          c.full_backtrace,
          cached,
          round_trips: round_trips,
        )
      end

      def report_reader_duration(elapsed_ms, row_count = nil, class_name = nil)
        current&.current_timer&.report_reader_duration(elapsed_ms, row_count, class_name)
      end

      def start_step(name)
        return unless current
        parent_timer = current.current_timer
        current.current_timer = current_timer = current.current_timer.add_child(name)
        [current_timer, parent_timer]
      end

      def finish_step(obj)
        return unless obj && current
        current_timer, parent_timer = obj
        current_timer.record_time
        current.current_timer = parent_timer
      end

      # perform a profiling step on given block
      def step(name, opts = nil)
        if current
          parent_timer = current.current_timer
          current.current_timer = current_timer = current.current_timer.add_child(name)
          begin
            yield if block_given?
          ensure
            current_timer.record_time
            current.current_timer = parent_timer
          end
        else
          yield if block_given?
        end
      end

      def unprofile_method(klass, method)
        with_profiling, without_profiling = profiling_method_names(method)

        if klass.method_defined?(with_profiling) || klass.private_method_defined?(with_profiling)
          visibility =
            if klass.private_method_defined?(without_profiling)
              :private
            elsif klass.protected_method_defined?(without_profiling)
              :protected
            end
          klass.send :alias_method, method, without_profiling
          klass.send(visibility, method) if visibility
          klass.send :remove_method, with_profiling
          klass.send :remove_method, without_profiling
          if (name_helper = ProfilingMethods.unregister_label_helper(klass, with_profiling)) &&
               (
                 klass.method_defined?(name_helper, false) ||
                   klass.private_method_defined?(name_helper, false)
               )
            klass.send :remove_method, name_helper
          end
        end
      end

      def counter_method(klass, method, &blk)
        self.profile_method(klass, method, :counter, &blk)
      end

      def uncounter_method(klass, method)
        self.unprofile_method(klass, method)
      end

      def profile_method(klass, method, type = :profile, &blk)
        default_name = type == :counter ? method.to_s : default_method_label(klass, method)
        with_profiling, without_profiling = profiling_method_names(method)

        if klass.method_defined?(with_profiling) || klass.private_method_defined?(with_profiling)
          return # dont double profile
        end

        visibility =
          if klass.private_method_defined?(method)
            :private
          elsif klass.protected_method_defined?(method)
            :protected
          end

        klass.send :alias_method, without_profiling, method

        simple_name =
          SIMPLE_METHOD_NAME_RE.match?(with_profiling.name) &&
            SIMPLE_METHOD_NAME_RE.match?(without_profiling.name)
        def_name =
          if simple_name
            with_profiling
          else
            ProfilingMethods.unique_helper_name(klass, "__mini_profiler_tmp_")
          end
        call_original =
          if simple_name
            "#{without_profiling}(...)"
          else
            "__send__(#{without_profiling.inspect}, ...)"
          end

        name_helper = nil
        if blk
          name_helper = ProfilingMethods.unique_helper_name(klass, "__mini_profiler_label_")
          klass.send(:define_method, name_helper) do |*args, **kwargs, &_orig|
            instance_exec(*args, **kwargs, &blk)
          end
          klass.send(:private, name_helper)
          name_expr = "#{name_helper}(...)"
        else
          name_expr = default_name.inspect
        end

        body =
          if type == :counter
            <<~RUBY
              def #{def_name}(...)
                current = ::Rack::MiniProfiler.current
                return #{call_original} unless current

                name = #{name_expr}
                parent_timer = current.current_timer
                start = ::Process.clock_gettime(::Process::CLOCK_MONOTONIC)
                begin
                  #{call_original}
                ensure
                  duration_ms = (::Process.clock_gettime(::Process::CLOCK_MONOTONIC) - start).to_f * 1000
                  parent_timer.add_custom(name, duration_ms, current.page_struct)
                end
              end
            RUBY
          else
            <<~RUBY
              def #{def_name}(...)
                current = ::Rack::MiniProfiler.current
                return #{call_original} unless current

                name = #{name_expr}
                parent_timer = current.current_timer
                current.current_timer = current_timer = parent_timer.add_child(name)
                begin
                  #{call_original}
                ensure
                  current_timer.record_time
                  current.current_timer = parent_timer
                end
              end
            RUBY
          end

        klass.module_eval(body, __FILE__, __LINE__ + 1)
        unless simple_name
          begin
            klass.send(:alias_method, with_profiling, def_name)
          ensure
            klass.send(:remove_method, def_name)
          end
        end
        ProfilingMethods.register_label_helper(klass, with_profiling, name_helper) if name_helper
        klass.send :alias_method, method, with_profiling
        if visibility
          klass.send(visibility, method)
          klass.send(visibility, with_profiling)
        end
      end

      def profile_singleton_method(klass, method, type = :profile, &blk)
        profile_method(klass.singleton_class, method, type, &blk)
      end

      def unprofile_singleton_method(klass, method)
        unprofile_method(klass.singleton_class, method)
      end

      # Add a custom timing. These are displayed similar to SQL/query time in
      # columns expanding to the right.
      #
      # type        - String counter type. Each distinct type gets its own column.
      # duration_ms - Duration of the call in ms. Either this or a block must be
      #               given but not both.
      #
      # When a block is given, calculate the duration by yielding to the block
      # and keeping a record of its run time.
      #
      # Returns the result of the block, or nil when no block is given.
      # For Redis, one counter spans a round trip, possibly carrying many commands.
      def counter(type, duration_ms = nil, commands: 1)
        return block_given? ? yield : nil if current.nil?

        result = nil
        if block_given?
          start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
          result = yield
          duration_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start).to_f * 1000
        end
        c = current
        return result if c.nil? || !request_authorized?
        c.current_timer.add_custom(type, duration_ms, c.page_struct, commands: commands)
        result
      end

      private

      def profiling_method_names(method)
        name = method.to_s
        if (match = PUNCTUATED_METHOD_NAME_RE.match(name))
          [
            :"#{match[1]}_with_mini_profiler#{match[2]}",
            :"#{match[1]}_without_mini_profiler#{match[2]}",
          ]
        else
          [:"#{name}_with_mini_profiler", :"#{name}_without_mini_profiler"]
        end
      end

      # "Foo.bar" for a singleton method of a named class or module, rather
      # than "#<Class:Foo> bar", which also renders as "# bar" in the popup.
      def default_method_label(klass, method)
        if klass.singleton_class?
          owner = klass.attached_object
          # Module#name, as a class may define its own `name` (a DSL setter, a display name)
          name = Module.instance_method(:name).bind_call(owner) if Module === owner
          return "#{name}.#{method}" if name
        end
        klass.to_s + " " + method.to_s
      end
    end
  end
end
