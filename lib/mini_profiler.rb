# frozen_string_literal: true

require "json"
require "erb"
require "rack"

if RUBY_VERSION.to_i >= 4
  require "cgi/escape"
else
  require "cgi"
end

require "mini_profiler/timer_struct"
require "mini_profiler/storage"
require "mini_profiler/config"
require "mini_profiler/profiling_methods"
require "mini_profiler/context"
require "mini_profiler/profile_summary"
require "mini_profiler/client_settings"
require "mini_profiler/gc_profiler"
require "mini_profiler/snapshots_transporter"
require "mini_profiler/views"
require "mini_profiler/actions"

module Rack
  class MiniProfiler
    include Actions
    include Views

    # ActionController::Live copies thread locals by reference. Share a mutable
    # decision even on the first visit, before there is a profiling context.
    AuthorizationState = Struct.new(:authorized)
    private_constant :AuthorizationState

    TRACE_FILTER_MAX_BYTES = 1024
    TRACE_FILTER_TIMEOUT = 0.05 # seconds per match
    TRACE_EXCEPTIONS_LIMIT = 1000
    TRACE_EXCEPTIONS_MAX_BYTES = 512 * 1024
    ANALYZE_MEMORY_MAX_TRACKED_STRINGS = 20_000
    CACHE_HEADERS_TO_STRIP = {
      "etag" => true,
      "date" => true,
      "cache-control" => true,
      "cdn-cache-control" => true,
      "surrogate-control" => true,
      "edge-control" => true,
      "x-accel-expires" => true,
      "expires" => true,
      "last-modified" => true,
      "pragma" => true,
      "age" => true,
    }.freeze
    BASE_TAG_RE = %r{<base[\s/>]}in
    BASE_SCAN_SMALL_CHUNK_BYTES = 4096
    BASE_SCAN_BUFFER_BYTES = 16_384
    HAS_APPEND_AS_BYTES = String.method_defined?(:append_as_bytes)
    CLOSING_BODY_RE = %r{</body>}i
    CLOSING_HTML_RE = %r{</html>}i
    CLOSING_BODY_RE_BIN = %r{</body>}in
    CLOSING_HTML_RE_BIN = %r{</html>}in
    UNSET_USER = Object.new.freeze
    private_constant :TRACE_FILTER_MAX_BYTES,
                     :TRACE_FILTER_TIMEOUT,
                     :TRACE_EXCEPTIONS_LIMIT,
                     :TRACE_EXCEPTIONS_MAX_BYTES,
                     :ANALYZE_MEMORY_MAX_TRACKED_STRINGS,
                     :CACHE_HEADERS_TO_STRIP,
                     :BASE_TAG_RE,
                     :BASE_SCAN_SMALL_CHUNK_BYTES,
                     :BASE_SCAN_BUFFER_BYTES,
                     :HAS_APPEND_AS_BYTES,
                     :CLOSING_BODY_RE,
                     :CLOSING_HTML_RE,
                     :CLOSING_BODY_RE_BIN,
                     :CLOSING_HTML_RE_BIN,
                     :UNSET_USER

    class << self
      include Rack::MiniProfiler::ProfilingMethods
      attr_accessor :subscribe_sql_active_record

      def patch_rails?
        !!defined?(Rack::MINI_PROFILER_ENABLE_RAILS_PATCHES)
      end

      # Profile IDs are bearer handles for stored results, so draw them from
      # the OS CSPRNG rather than the process-wide Mersenne Twister.
      def generate_id
        Random.urandom(13).unpack1("H*")
      end

      def reset_config
        @config = Config.default
      end

      # So we can change the configuration if we want
      def config
        @config ||= Config.default
      end

      def current
        Thread.current[:mini_profiler_private]
      end

      def current=(c)
        # we use TLS cause we need access to this from sql blocks and code blocks that have no access to env
        Thread.current[:mini_profiler_snapshot_custom_fields] = nil
        Thread.current[:mp_ongoing_snapshot] = nil
        Thread.current[:mini_profiler_private] = c
      end

      def add_snapshot_custom_field(key, value)
        thread_var_key = :mini_profiler_snapshot_custom_fields
        Thread.current[thread_var_key] ||= {}
        Thread.current[thread_var_key][key] = value
      end

      def get_snapshot_custom_fields
        Thread.current[:mini_profiler_snapshot_custom_fields]
      end

      # discard existing results, don't track this request
      def discard_results
        self.current.discard = true if current
      end

      def create_current(env = {}, options = {})
        # profiling the request
        context = Context.new
        context.inject_js =
          config.auto_inject && (!env["HTTP_X_REQUESTED_WITH"].eql? "XMLHttpRequest")
        context.page_struct = TimerStruct::Page.new(env)
        context.current_timer = context.page_struct[:root]
        self.current = context
      end

      def authorize_request
        (Thread.current[:mp_authorization] ||= AuthorizationState.new).authorized = true
      end

      def deauthorize_request
        Thread.current[:mp_authorization]&.authorized = nil
      end

      def request_authorized?
        Thread.current[:mp_authorization]&.authorized
      end

      def advanced_tools_message
        <<~TEXT
          This feature is disabled by default, to enable set the enable_advanced_debugging_tools option to true in Mini Profiler config.
        TEXT
      end

      def binds_to_params(binds)
        return if binds.nil? || config.max_sql_param_length == 0
        params =
          binds.map do |c|
            if c.kind_of?(Array)
              [c.first, c.last]
            elsif c.respond_to?(:name) && c.respond_to?(:value) # ActiveRecord::Relation::QueryAttribute
              [c.name, c.value]
            else # Time, String, Integer
              ["param", c]
            end
          end
        if (skip = config.skip_sql_param_names)
          params.map { |(n, v)| n =~ skip ? [n, nil] : [n, v] }
        else
          params
        end
      end

      def snapshots_transporter?
        !!config.snapshots_transport_destination_url && !!config.snapshots_transport_auth_key
      end

      def redact_sql_queries?
        Thread.current[:mp_ongoing_snapshot] == true &&
          Rack::MiniProfiler.config.snapshots_redact_sql_queries
      end
    end

    #
    # options:
    # :auto_inject - should script be automatically injected on every html page (not xhr)
    def initialize(app, config = nil)
      MiniProfiler.config.merge!(config)
      @config = MiniProfiler.config
      @app = app
      @config.base_url_path += "/" unless @config.base_url_path.end_with? "/"
      unless @config.storage_instance
        @config.storage_instance = @config.storage.new(@config.storage_options)
      end
      @storage = @config.storage_instance
      @can_list_flamegraphs = store_implements?(:flamegraphs)
      @can_list_snapshots =
        (store_implements?(:snapshots_overview) || store_implements?(:fetch_snapshots_overview)) &&
          (store_implements?(:snapshots_group) || store_implements?(:fetch_snapshots_group))
      @can_load_snapshot = store_implements?(:load_snapshot)
      @can_sample_snapshots =
        store_implements?(:should_take_snapshot?) &&
          (store_implements?(:push_snapshot) || MiniProfiler.snapshots_transporter?)
      if @config.snapshot_every_n_requests > 0 && !@can_sample_snapshots
        warn "Rack::MiniProfiler: #{@storage.class} does not support snapshot sampling. Use MemoryStore or RedisStore."
      end
    end

    def user(env)
      @config.user_provider.call(env)
    end

    def current
      MiniProfiler.current
    end

    def current=(c)
      MiniProfiler.current = c
    end

    def config
      @config
    end

    def advanced_debugging_enabled?
      config.enable_advanced_debugging_tools
    end

    def tool_disabled_message(client_settings)
      client_settings.handle_cookie(text_result(Rack::MiniProfiler.advanced_tools_message))
    end

    def call(env)
      outer_context = current
      outer_auth_state = Thread.current[:mp_authorization]
      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      initial_authorized = outer_auth_state&.authorized unless @config.authorization_required?
      Thread.current[:mp_authorization] = AuthorizationState.new(initial_authorized)
      client_settings = ClientSettings.new(env, @storage, start)

      status = headers = body = nil
      path = env["PATH_INFO"]
      path = path.sub("//", "/") if path.include?("//")

      # Someone (e.g. Rails engine) could change the SCRIPT_NAME so we save it
      env["RACK_MINI_PROFILER_ORIGINAL_SCRIPT_NAME"] = ENV["PASSENGER_BASE_URI"] ||
        env["SCRIPT_NAME"]

      report = live_report(env, path)
      # An explicit report takes precedence over all legacy substring matches.
      actions = report ? {} : env
      skip_it =
        matches_action?("skip", actions) ||
          (
            @config.skip_paths &&
              @config.skip_paths.any? do |p|
                if p.instance_of?(String)
                  path.start_with?(p)
                elsif p.instance_of?(Regexp)
                  p.match?(path)
                end
              end
          )
      if skip_it
        # preserve_cookie to ensure we don't deauthorize the request (delete the auth cookie) when loading assets
        return client_settings.handle_cookie(@app.call(env), preserve_cookie: true)
      end

      skip_it = (@config.pre_authorize_cb && !@config.pre_authorize_cb.call(env))
      requests_page = path == "/rack-mini-profiler/requests"

      if skip_it ||
           (
             @config.authorization_required? &&
               !(requests_page && MiniProfiler.request_authorized?) &&
               !client_settings.has_valid_cookie?
           )
        if take_snapshot?(path)
          return client_settings.handle_cookie(take_snapshot(env, start))
        else
          return client_settings.handle_cookie(@app.call(env))
        end
      end

      # handle all /mini-profiler requests here
      if path.start_with? @config.base_url_path
        file_name = path.sub(@config.base_url_path, "")

        case file_name
        when "settings"
          return serve_settings(env, client_settings)
        when "results"
          return serve_results(env)
        when "snapshots"
          self.current = nil
          return serve_snapshot(env)
        when "flamegraphs"
          return serve_flamegraphs(env)
        when "flamegraph"
          return serve_flamegraph(env)
        when "memory"
          return serve_memory(env)
        end

        # Asset requests never run application authorization; keep the cookie.
        return(
          client_settings.handle_cookie(
            serve_file(env, file_name: file_name),
            preserve_cookie: true,
          )
        )
      end

      has_disable_cookie = client_settings.disable_profiling?
      # manual session disable / enable
      skip_it = true if matches_action?("disable", actions) || has_disable_cookie

      skip_it = false if matches_action?("enable", actions)

      if skip_it || !config.enabled
        status, headers, body = @app.call(env)
        client_settings.disable_profiling = true
        return client_settings.handle_cookie([status, headers, body])
      end

      # remember that profiling is not disabled (ie enabled)
      client_settings.disable_profiling = false

      if requests_page && @config.authorization_required?
        # The viewer has no controller. A valid cookie permits rendering it, not
        # running debugging commands or extending the application's authorization.
        MiniProfiler.create_current(env, @config)
        page = finish_page(env, 200, start, notify: false)
        result = save_and_inject(env, page, requests_page_response)
        client_settings.write!(result[1], preserve_auth: !MiniProfiler.request_authorized?)
        return result
      end

      return profile_memory_async(env, client_settings, start) if report == :async_memory

      # profile gc
      if matches_action?("profile-gc", actions)
        current.measure = false if current
        return serve_profile_gc(env, client_settings)
      end

      # profile memory
      if matches_action?("profile-memory", actions)
        return serve_profile_memory(env, client_settings)
      end

      # any other requests past this point are going to the app to be profiled

      MiniProfiler.create_current(env, @config)

      if matches_action?("normal-backtrace", actions)
        client_settings.backtrace_level = ClientSettings::BACKTRACE_NORMAL
      elsif matches_action?("no-backtrace", actions)
        client_settings.backtrace_level = ClientSettings::BACKTRACE_NONE
      elsif matches_action?("full-backtrace", actions)
        client_settings.backtrace_level = ClientSettings::BACKTRACE_FULL
      end

      current.skip_backtrace = true if client_settings.backtrace_none?
      current.full_backtrace = true if client_settings.backtrace_full?

      flamegraph = nil

      trace_exceptions = matches_action?("trace-exceptions", actions) && defined?(TracePoint)
      status, headers, body, exceptions, trace = nil
      dropped_exceptions = 0

      if trace_exceptions
        exceptions = []
        request_fiber = Fiber.current
        trace =
          TracePoint.new(:raise) do |tp|
            next unless Fiber.current.equal?(request_fiber)

            if exceptions.size < TRACE_EXCEPTIONS_LIMIT
              exceptions << tp.raised_exception
            else
              dropped_exceptions += 1
            end
          end
        trace.enable(target_thread: Thread.current)
      end

      begin
        # Strip all the caching headers so we don't get 304s back
        #  This solves a very annoying bug where rack mini profiler never shows up
        if config.disable_caching
          env["HTTP_IF_MODIFIED_SINCE"] = ""
          env["HTTP_IF_NONE_MATCH"] = ""
        end

        orig_accept_encoding = env["HTTP_ACCEPT_ENCODING"]
        # Prevent response body from being compressed
        env["HTTP_ACCEPT_ENCODING"] = "identity" if config.suppress_encoding

        if matches_action?("flamegraph", actions) || matches_action?("flamegraph_embed", actions) ||
             matches_action?("async-flamegraph", actions) ||
             referer_matches_action?("async-flamegraph", actions)
          if defined?(StackProf) && StackProf.respond_to?(:run)
            options =
              action_parameters(env)&.values_at(
                "flamegraph_sample_rate",
                "flamegraph_mode",
                "flamegraph_ignore_gc",
              )
            unless options&.all? { |option|
                     option.nil? || (String === option && option.valid_encoding?)
                   }
              return(
                client_settings.handle_cookie(
                  text_result("Invalid flamegraph options.", status: 400),
                )
              )
            end

            # do not sully our profile with mini profiler timings
            current.measure = false
            sample_rate_param, mode_param, ignore_gc_param = options

            parsed_rate = sample_rate_param && Float(sample_rate_param, exception: false)
            if parsed_rate && parsed_rate > 0 && parsed_rate < 1000 &&
                 (parsed_rate * 1000).to_i.between?(1, 999_999)
              sample_rate = parsed_rate
            else
              sample_rate = config.flamegraph_sample_rate
            end

            if mode_param && %i[cpu wall object custom].include?(mode_param.to_sym)
              mode = mode_param.to_sym
            else
              mode = config.flamegraph_mode
            end

            if ignore_gc_param
              ignore_gc = ignore_gc_param == "true"
            else
              ignore_gc = config.flamegraph_ignore_gc
            end

            flamegraph =
              StackProf.run(
                mode: mode,
                raw: true,
                aggregate: false,
                interval: (sample_rate * 1000).to_i,
                ignore_gc: ignore_gc,
              ) { status, headers, body = @app.call(env) }
          else
            message =
              "Please install the stackprof gem and require it: add gem 'stackprof' to your Gemfile"
            status, headers, body = @app.call(env)
            return client_settings.handle_cookie([status, headers, body]) if discard_profile?

            body.close if body.respond_to? :close

            return(
              client_settings.handle_cookie(text_result(message, status: status, headers: headers))
            )
          end
        elsif requests_page
          status, headers, body = requests_page_response
        else
          status, headers, body = @app.call(env)
        end
      ensure
        trace.disable if trace
        env["HTTP_ACCEPT_ENCODING"] = orig_accept_encoding if config.suppress_encoding
      end

      return status, headers, body if report && report_passthrough?(env, status, headers, body)

      return client_settings.handle_cookie([status, headers, body]) if discard_profile?

      if report
        begin
          page = finish_page(env, status, start)
          result = save_report(env, page, report)
          return client_settings.handle_cookie(result)
        ensure
          body.close if body.respond_to?(:close)
        end
      end

      # we must do this here, otherwise current[:discard] is not being properly treated
      if trace_exceptions
        body.close if body.respond_to? :close

        unless filter_trace_exceptions(exceptions, action_parameters(env))
          return(
            client_settings.handle_cookie(
              text_result("Invalid trace-exceptions options.", status: 400),
            )
          )
        end

        return(
          client_settings.handle_cookie(dump_exceptions(exceptions, truncated: dropped_exceptions))
        )
      end

      if matches_action?("env", env)
        return tool_disabled_message(client_settings) if !advanced_debugging_enabled?
        body.close if body.respond_to? :close
        return client_settings.handle_cookie(dump_env env)
      end

      if matches_action?("analyze-memory", env)
        return tool_disabled_message(client_settings) if !advanced_debugging_enabled?
        body.close if body.respond_to? :close
        return client_settings.handle_cookie(analyze_memory)
      end

      if matches_action?("help", env)
        body.close if body.respond_to? :close
        return client_settings.handle_cookie(help(client_settings, env))
      end

      page_struct = finish_page(env, status, start, notify: !requests_page && !flamegraph)

      if flamegraph &&
           (matches_action?("flamegraph", env) || matches_action?("flamegraph_embed", env))
        body.close if body.respond_to? :close
        # The in-page viewer needs only the sampled data, not a second HTML page.
        if env["HTTP_ACCEPT"] == "application/vnd.rack-mini-profiler+json"
          headers =
            REPORT_HEADERS.merge(Rack::CONTENT_TYPE => "application/json", "vary" => "Accept")
          return client_settings.handle_cookie([200, headers, [JSON.generate(flamegraph)]])
        end
        result = self.flamegraph(flamegraph, path, env)
        result[1]["vary"] = "Accept"
        return client_settings.handle_cookie(result)
      elsif flamegraph # async-flamegraph
        page_struct[:has_flamegraph] = true
        page_struct[:flamegraph] = flamegraph
      end

      client_settings.handle_cookie(save_and_inject(env, page_struct, [status, headers, body]))
    ensure
      # Make sure this always happens, restoring the context of an outer request on the same thread
      self.current = outer_context
      Thread.current[:mp_authorization] = outer_auth_state
    end

    def matches_action?(action, env)
      return true if env["HTTP_X_RACK_MINI_PROFILER"] == action

      query_has_action?(env["QUERY_STRING"], @config.profile_parameter, action)
    end

    def action_parameters(env)
      Rack::Utils.parse_nested_query(env["QUERY_STRING"])
    rescue Rack::QueryParser::InvalidParameterError,
           Rack::QueryParser::ParameterTypeError,
           Rack::QueryParser::ParamsTooDeepError,
           RangeError
      nil
    end

    def inject_profiler(env, status, headers, body, page_user: UNSET_USER)
      # mini profiler is meddling with stuff, we can not cache cause we will get incorrect data
      # Rack::ETag has already inserted some nonesense in the chain
      content_type = headers[Rack::CONTENT_TYPE]

      original_cache_control = headers[Rack::CACHE_CONTROL]
      if original_cache_control.nil?
        headers.each do |name, value|
          if name.casecmp?(Rack::CACHE_CONTROL)
            original_cache_control = value
            break
          end
        end
      end
      headers[
        "x-miniprofiler-original-cache-control"
      ] = original_cache_control unless original_cache_control.nil?

      if config.disable_caching
        headers.keys.each do |name|
          downcased = name.downcase
          if CACHE_HEADERS_TO_STRIP.key?(downcased) || downcased.end_with?("-cdn-cache-control")
            headers.delete(name)
          end
        end
        headers[Rack::CACHE_CONTROL] = "no-store, must-revalidate, private, max-age=0"
      end

      add_results_path(env, headers, current.page_struct[:id])
      if current.page_struct[:has_flamegraph]
        add_path_header(headers, "x-miniprofiler-flamegraph-path", flamegraph_path(env))
      elsif current.page_struct[:has_memory_report]
        path = resource_path(env, "memory", id: current.page_struct[:id])
        add_path_header(headers, "x-miniprofiler-memory-path", path)
      end

      # Redirects and errors have stored profiles, but never get the badge.
      return if status >= 300

      ids_header = nil
      if headers.is_a?(Hash)
        ids_header =
          (
            if page_user.equal?(UNSET_USER)
              ids_comma_separated(env)
            else
              ids_for_user(page_user).join(",")
            end
          )
        headers["x-miniprofiler-ids"] = ids_header
      end

      if current.inject_js && content_type =~ %r{text/html}
        # Inserting bytes into an already transfer-encoded body would invalidate
        # chunk sizes. Leave enumeration and close to the server.
        return if headers.any? { |name, _| name.casecmp?(Rack::TRANSFER_ENCODING) }

        fragments = String === body ? [body] : body
        chunks = []
        absolute_urls = false
        buf = nil
        total_bytes = 0
        fragments.each do |fragment|
          # Snapshot mutable fragments before measuring/scanning in case the
          # body reuses a single buffer or yields the same String twice.
          fragment = fragment.dup unless fragment.frozen?
          chunks << fragment
          len = fragment.bytesize
          total_bytes += len
          next if absolute_urls || len == 0

          # A <base> can redirect even root-relative URLs. Batch small chunks
          # into one binary buffer and retain its last 5 bytes across flushes
          # and chunk boundaries so split tags are caught with a single regex.
          if len < BASE_SCAN_SMALL_CHUNK_BYTES
            buf ||= String.new(encoding: Encoding::ASCII_8BIT, capacity: BASE_SCAN_BUFFER_BYTES)
            if HAS_APPEND_AS_BYTES
              buf.append_as_bytes(fragment)
            else
              buf << (fragment.encoding == Encoding::ASCII_8BIT ? fragment : fragment.b)
            end
            if buf.bytesize >= BASE_SCAN_BUFFER_BYTES
              if BASE_TAG_RE.match?(buf)
                absolute_urls = true
                next
              end
              buf.bytesplice(0, buf.bytesize - 5, "")
            end
          else
            if buf && !buf.empty?
              append_bytes(buf, fragment, 0, 5)
              if BASE_TAG_RE.match?(buf)
                absolute_urls = true
                next
              end
              buf.clear
            end
            bytes = fragment.encoding == Encoding::ASCII_8BIT ? fragment : fragment.b
            if BASE_TAG_RE.match?(bytes)
              absolute_urls = true
              next
            end
            buf ||= String.new(encoding: Encoding::ASCII_8BIT, capacity: 10)
            append_bytes(buf, fragment, len - 5, 5)
          end
        end
        absolute_urls = true if !absolute_urls && buf && buf.bytesize >= 6 &&
          BASE_TAG_RE.match?(buf)
        body.close if body.respond_to? :close

        target_index = nil
        insert_byte_index = nil
        (chunks.length - 1).downto(0) do |i|
          if (pos = closing_tag_byte_index(chunks[i]))
            target_index = i
            insert_byte_index = pos
            break
          end
        end
        if target_index
          script = get_profile_script(env, headers, absolute_urls: absolute_urls, ids: ids_header)
          before_size = chunks[target_index].bytesize
          chunks[target_index] = inject(chunks[target_index], script, byte_index: insert_byte_index)
          total_bytes += chunks[target_index].bytesize - before_size
        end
        response = Rack::Response.new(chunks, status, headers)
        response.set_header(Rack::CONTENT_LENGTH, total_bytes.to_s) unless chunks.empty?
        response.finish
      else
        nil
      end
    end

    def inject(fragment, script = nil, index: nil, byte_index: nil)
      # find explicit or implicit body
      byte_index = closing_tag_byte_index(fragment) if index.nil? && byte_index.nil?
      if index || byte_index
        script ||= yield
        # if for whatever crazy reason we dont get a utf string,
        #   just force the encoding, no utf in the mp scripts anyway
        if script.respond_to?(:encoding) && script.respond_to?(:force_encoding) &&
             script.encoding != fragment.encoding
          script = script.dup if script.frozen?
          script = script.force_encoding(fragment.encoding)
        end

        safe_script = script
        safe_script = script.html_safe if script.respond_to?(:html_safe)
        return fragment if safe_script.empty?

        fragment = fragment.dup if fragment.frozen?
        if byte_index
          fragment.bytesplice(byte_index, 0, safe_script)
        else
          fragment.insert(index, safe_script)
        end
      else
        fragment
      end
    end

    def dump_exceptions(exceptions, truncated: 0)
      body = "Exceptions raised during request\n\n".dup
      if exceptions.empty?
        body << "No exceptions raised"
        if truncated > 0
          body << "\n(#{truncated} additional exceptions omitted; capture limit reached)"
        end
      else
        body << "Exceptions: (#{exceptions.size} total)\n"
        if truncated > 0
          body << "(#{truncated} additional exceptions omitted; capture limit reached)\n"
        end
        exceptions
          .group_by(&:class)
          .each do |klass, exceptions_per_class|
            body << "  #{klass.name || klass} (#{exceptions_per_class.size})\n"
          end

        body << "\nBacktraces\n"
        exceptions.each_with_index do |e, i|
          entry = format_traced_exception(e, i + 1)
          if body.bytesize + entry.bytesize > TRACE_EXCEPTIONS_MAX_BYTES
            body << "[Exceptions output truncated]\n"
            break
          end
          body << entry
        end
      end
      text_result(body)
    end

    def dump_env(env)
      body = "Rack Environment\n---------------\n".dup
      env.each { |k, v| body << "#{k}: #{v}\n" }

      body << "\n\nEnvironment\n---------------\n"
      ENV.each { |k, v| body << "#{k}: #{v}\n" }

      body << "\n\nRuby Version\n---------------\n"
      body << "#{RUBY_VERSION} p#{RUBY_PATCHLEVEL}\n"

      body << "\n\nInternals\n---------------\n"
      body << "Storage Provider #{config.storage_instance}\n"
      current_user = user(env)
      body << "User #{current_user}\n"
      begin
        body << config.storage_instance.diagnostics(current_user)
      rescue StandardError
        "no diagnostics implemented for storage"
      end

      text_result(body)
    end

    def trim_strings(strings, max_size)
      strings.sort! { |a, b| b[1] <=> a[1] }
      i = 0
      strings.delete_if { |_| (i += 1) > max_size }
    end

    def analyze_memory
      locked = MemoryReport::LOCK.try_lock
      unless locked
        return text_result("Memory analysis is already in progress in this process.", status: 503)
      end

      require "objspace"

      GC.start

      trunc = lambda { |str| utf8_scrub(str.length > 200 ? str[0, 200] : str) }

      body = "ObjectSpace stats:\n\n".dup

      counts = ObjectSpace.count_objects
      total_strings = counts[:T_STRING]

      body << counts.sort { |a, b| b[1] <=> a[1] }.map { |k, v| "#{k}: #{v}" }.join("\n")

      strings = []
      string_counts = Hash.new(0)
      sample_strings = []

      max_size = 1000
      sample_every = [total_strings / max_size, 1].max

      i = 0
      ObjectSpace.each_object(String) do |str|
        i += 1
        truncated = trunc.call(str)
        if string_counts.key?(truncated)
          string_counts[truncated] += 1
        elsif string_counts.size < ANALYZE_MEMORY_MAX_TRACKED_STRINGS
          string_counts[truncated] = 1
        else
          string_counts.delete_if { |_, count| count == 1 }
          if string_counts.size >= ANALYZE_MEMORY_MAX_TRACKED_STRINGS
            top = string_counts.max_by(max_size * 4) { |_, count| count }
            string_counts.clear
            top.each { |k, v| string_counts[k] = v }
          end
          string_counts[truncated] = 1
        end
        strings << [truncated, str.length]
        if sample_strings.length < max_size && i % sample_every == 0
          sample_strings << [truncated, str.length]
        end
        trim_strings(strings, max_size) if strings.length > max_size * 2
      end

      trim_strings(strings, max_size)

      body << "\n\n\n1000 Largest strings:\n\n"
      body << strings.map { |s, len| "#{s}\n(len: #{len})\n\n" }.join("\n")

      body << "\n\n\n1000 Sample strings:\n\n"
      body << sample_strings.map { |s, len| "#{s}\n(len: #{len})\n\n" }.join("\n")

      body << "\n\n\n1000 Most common strings:\n\n"
      body << string_counts
        .max_by(max_size) { |_, count| count }
        .map { |s, count| "#{s}\n(x #{count})\n\n" }
        .join("\n")

      text_result(body)
    ensure
      MemoryReport::LOCK.unlock if locked
    end

    def text_result(body, status: 200, headers: nil)
      report_headers = REPORT_HEADERS.merge(Rack::CONTENT_TYPE => "text/plain; charset=utf-8")
      if headers
        # The replacement report may inherit headers from the app, with different casing.
        if headers.any? { |name, value|
             name.casecmp?("x-frame-options") && value.to_s.strip.casecmp?("DENY")
           }
          report_headers["x-frame-options"] = "DENY"
        end
        overridden = report_headers.keys.map(&:downcase) << Rack::CONTENT_LENGTH.downcase
        report_headers =
          headers.reject { |name, _| overridden.include?(name.downcase) }.merge(report_headers)
      end
      [status, report_headers, [body]]
    end

    def ids(env)
      ids_for_user(user(env))
    end

    def ids_comma_separated(env)
      ids(env).join(",")
    end

    def flamegraph_path(env)
      resource_path(env, "flamegraph", id: current.page_struct[:id])
    end

    # cancels automatic injection of profile script for the current page
    def cancel_auto_inject(env)
      current.inject_js = false
    end

    def cache_control_value
      86_400
    end

    private

    def query_has_action?(qs, param, action)
      return false if qs.nil? || qs.empty?

      if param == "pp"
        return false unless qs.include?("pp=")
        needle = "pp=#{action}"
      else
        param_str = param.to_s
        return false unless qs.include?(param_str)
        needle = "#{param_str}=#{action}"
      end

      needle_bytes = needle.bytesize
      qs_bytes = qs.bytesize
      offset = 0
      while (idx = qs.byteindex(needle, offset))
        before_ok = idx == 0 || qs.getbyte(idx - 1) == 38 # '&'
        after_idx = idx + needle_bytes
        after_ok = after_idx == qs_bytes || qs.getbyte(after_idx) == 38 # '&'
        return true if before_ok && after_ok

        offset = idx + needle_bytes
      end
      false
    end

    def referer_matches_action?(action, env)
      referer = env["HTTP_REFERER"]
      return false if referer.nil? || referer.empty?

      q_idx = referer.byteindex("?")
      return false unless q_idx

      query = referer.byteslice(q_idx + 1, referer.bytesize - q_idx - 1)
      if (frag_idx = query.byteindex("#"))
        query = query.byteslice(0, frag_idx)
      end
      query_has_action?(query, @config.profile_parameter, action)
    end

    def utf8_scrub(str)
      s = str.to_s
      if s.encoding == Encoding::UTF_8
        s.valid_encoding? ? s : s.scrub
      elsif s.encoding == Encoding::ASCII_8BIT
        s.dup.force_encoding(Encoding::UTF_8).scrub
      else
        s.encode(Encoding::UTF_8, invalid: :replace, undef: :replace)
      end
    rescue EncodingError
      s.b.force_encoding(Encoding::UTF_8).scrub
    end

    def format_traced_exception(exception, index)
      first_line = utf8_scrub(exception.message).lines.first&.chomp.to_s
      backtrace = Array(exception.backtrace).map { |line| utf8_scrub(line) }.join("\n  ")
      "##{index}: #{exception.class} - \"#{first_line}\"\n  #{backtrace}\n\n"
    rescue StandardError => e
      "##{index}: #{exception.class} - [unformattable exception: #{e.class}]\n\n"
    end

    def filter_trace_exceptions(exceptions, params)
      return false unless params

      filter = params["trace_exceptions_filter"]
      return true if filter.nil?
      unless String === filter && filter.valid_encoding? &&
               filter.bytesize <= TRACE_FILTER_MAX_BYTES
        return false
      end

      regexp = Regexp.new(filter, timeout: TRACE_FILTER_TIMEOUT)
      exceptions.reject! { |ex| regexp.match?(ex.class.name) }
      true
    rescue RegexpError, Encoding::CompatibilityError
      false
    end

    def discard_profile?
      current&.discard || (config.authorization_required? && !MiniProfiler.request_authorized?)
    end

    def profile_memory_async(env, client_settings, start)
      MiniProfiler.create_current(env, @config)
      current.measure = false
      # Leave the response body (including streams) entirely to the server.
      current.inject_js = false
      called = false
      response = nil
      options = MemoryReport.options(env, async: true) if advanced_debugging_enabled? &&
        MemoryReport.available?
      if options
        report =
          MemoryReport.capture(options, async: true, logger: config.logger) do
            called = true
            response = @app.call(env)
          end
      end
      # A full hijack can return nil. Only fall back if the block never ran.
      response = @app.call(env) unless called
      return response if !response || report_passthrough?(env, *response)
      return client_settings.handle_cookie(response) if !report || discard_profile?

      page = finish_page(env, response[0], start, notify: false)
      text = MemoryReport.format(report, logger: config.logger) if TimerStruct::Page.owner(
        page[:user],
      )
      if text
        page[:memory_report] = text
        page[:has_memory_report] = true
        response = save_and_inject(env, page, response)
      end
      client_settings.handle_cookie(response)
    end

    def finish_page(env, status, start, notify: true)
      page = current.page_struct
      page[:root].record_time((Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000)
      page[:response_status] = status.to_i
      page[:user] = user(env)
      notify_profile_complete(page) if notify && config.on_profile_complete
      page
    end

    def notify_profile_complete(page)
      # Do not charge SQL or other work performed by the callback to the request.
      context = current
      self.current = nil
      config.on_profile_complete.call(ProfileSummary.from_page(page))
    rescue StandardError => e
      config.logger&.warn("MiniProfiler on_profile_complete failed: #{e.class}")
    ensure
      self.current = context
    end

    def requests_page_response
      # Script injection mutates the HTML in place, so copy the shared template.
      [200, PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "text/html"), [blank_page_html.dup]]
    end

    def save_and_inject(env, page, response)
      return response if @storage.save(page) == false
      # Track all requests, including POSTs and redirects, until the badge loads them.
      @storage.set_unviewed(page[:user], page[:id])

      status, headers, body = response
      return response if status < 200

      inject_profiler(env, status, headers, body, page_user: page[:user]) || response
    rescue Exception => e
      @config.storage_failure&.call(e)
      response
    end

    def ids_for_user(current_user)
      all = ([current.page_struct[:id]] + (@storage.get_unviewed_ids(current_user) || [])).uniq
      if all.size > @config.max_traces_to_show
        all = all[0...@config.max_traces_to_show]
        @storage.set_all_unviewed(current_user, all)
      end
      all
    end

    def closing_tag_byte_index(chunk)
      return nil unless chunk.encoding.ascii_compatible?

      if chunk.valid_encoding?
        chunk.byterindex(CLOSING_BODY_RE) || chunk.byterindex(CLOSING_HTML_RE)
      else
        bytes = chunk.b
        bytes.rindex(CLOSING_BODY_RE_BIN) || bytes.rindex(CLOSING_HTML_RE_BIN)
      end
    end

    def append_bytes(buf, str, offset, count)
      i = 0
      while i < count
        buf << str.getbyte(offset + i)
        i += 1
      end
    end

    def save_report(env, page, report)
      begin
        @storage.save(page)
        id = page[:id]
      rescue => e
        config.storage_failure&.call(e)
      end

      if report == :results
        result = html_report(env, page)
        add_results_path(env, result[1], id) if id
      else
        result = markdown_report(env, page, report, id)
        result[1]["x-miniprofiler-agent-id"] = id if id
      end
      result
    end

    def add_results_path(env, headers, id)
      add_path_header(headers, "x-miniprofiler-results-path", result_path(env, id))
    end

    def add_path_header(headers, name, path)
      headers[name] = path if path && path.bytesize <= 2048
    end

    def rails_route_from_path(path, method)
      if defined?(Rails) && defined?(ActionController::RoutingError)
        hash = Rails.application.routes.recognize_path(path, method: method)
        "#{hash[:controller]}##{hash[:action]}" if hash && hash[:controller] && hash[:action]
      end
    rescue ActionController::RoutingError
      nil
    end

    # AbstractStore declares optional methods that raise NotImplementedError.
    def store_implements?(name)
      @storage.respond_to?(name) && @storage.method(name).owner != AbstractStore
    end

    def take_snapshot?(path)
      @can_sample_snapshots && @config.snapshot_every_n_requests > 0 &&
        !path.start_with?(@config.base_url_path) &&
        @storage.should_take_snapshot?(@config.snapshot_every_n_requests)
    end

    def take_snapshot(env, start)
      # Strip the query only from profiler names, leaving the application's env intact.
      MiniProfiler.create_current(env.merge("QUERY_STRING" => ""), @config)
      Thread.current[:mp_ongoing_snapshot] = true
      results = @app.call(env)
      status = results[0].to_i
      if status >= 200 && status < 300
        page_struct = current.page_struct
        page_struct[:root].record_time(
          (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start) * 1000,
        )
        page_struct[:response_status] = status
        custom_fields = MiniProfiler.get_snapshot_custom_fields
        page_struct[:custom_fields] = custom_fields if custom_fields
        if Rack::MiniProfiler.snapshots_transporter?
          Rack::MiniProfiler::SnapshotsTransporter.transport(page_struct)
        else
          group_name =
            rails_route_from_path(page_struct[:request_path], page_struct[:request_method])
          group_name ||= page_struct[:request_path]
          group_name = "#{page_struct[:request_method]} #{group_name}"
          @storage.push_snapshot(page_struct, group_name, @config)
        end
      end
      self.current = nil
      results
    end
  end
end
