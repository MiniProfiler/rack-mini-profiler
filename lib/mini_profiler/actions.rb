# frozen_string_literal: true

require "uri"
require "mini_profiler/memory_report"

module Rack
  class MiniProfiler
    module Actions
      PROFILER_HEADERS = {
        Rack::CACHE_CONTROL => "no-store",
        "x-content-type-options" => "nosniff",
        "referrer-policy" => "no-referrer",
        "x-frame-options" => "SAMEORIGIN",
      }.freeze

      # The in-page viewer must distinguish reports from ordinary app responses
      # when a request is skipped, discarded or no longer authorized.
      REPORT_HEADERS = PROFILER_HEADERS.merge("x-miniprofiler-report" => "1").freeze

      def serve_settings(env, client_settings)
        request = Rack::Request.new(env)
        headers = PROFILER_HEADERS.dup
        if request.post?
          return 403, headers, [] unless env["HTTP_X_REQUESTED_WITH"] == "XMLHttpRequest"
          return 415, headers, [] unless request.media_type == "application/x-www-form-urlencoded"
          return 400, headers, [] unless update_setting(request, client_settings)
        elsif !request.get?
          return 405, headers.merge("allow" => "GET, POST"), []
        end

        data = {
          globallyEnabled: !!config.enabled,
          enabled: !!config.enabled && !client_settings.disable_profiling?,
          backtrace:
            ClientSettings::BACKTRACE_LEVELS.key(client_settings.effective_backtrace_level) ||
              :normal,
          advanced: !!advanced_debugging_enabled?,
          parameter: config.profile_parameter,
          scriptName: safe_script_name(env),
        }
        data[:commands] = help_commands if request.get?
        headers[Rack::CONTENT_TYPE] = "application/json"
        client_settings.write!(headers, preserve_auth: true) if request.post?
        [200, headers, [data.to_json]]
      end

      def update_setting(request, client_settings)
        # Even a fully percent-encoded setting fits in 64 bytes. Keep duplicate keys visible.
        body = request.body&.read(65).to_s
        return false if body.bytesize > 64 || !body.ascii_only?

        pairs = URI.decode_www_form(body)
        return false unless pairs.size == 1

        key, value = pairs.first
        if key == "enabled" && %w[true false].include?(value)
          client_settings.disable_profiling = value == "false"
        elsif key == "backtrace" && %w[none normal full].include?(value)
          client_settings.backtrace_level = ClientSettings::BACKTRACE_LEVELS.fetch(value.to_sym)
        else
          return false
        end
        true
      end

      SNAPSHOTS_UNAVAILABLE =
        "This storage backend does not support snapshots. Use MemoryStore or RedisStore."

      def serve_snapshot(env)
        return text_result(SNAPSHOTS_UNAVAILABLE, status: 404) unless @can_list_snapshots

        params = action_parameters(env)
        group_name = params["group_name"] if params
        unless params && (group_name.nil? || (String === group_name && group_name.valid_encoding?))
          return text_result("Invalid snapshot group.", status: 400)
        end

        headers = PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "text/html")
        if group_name
          list =
            snapshot_rows(@storage.snapshots_group(group_name)) do |snapshot|
              url_for_snapshot(snapshot[:id], group_name, env)
            end
          data = { group_name: group_name, list: list }
        else
          list =
            snapshot_rows(@storage.snapshots_overview) do |group|
              url_for_snapshots_group(group[:name], env)
            end
          data = {
            page: "overview",
            list: list,
            snapshot_every_n_requests: config.snapshot_every_n_requests,
            transporting: MiniProfiler.snapshots_transporter?,
          }
        end
        data_html = <<~HTML
          <div style="display: none;" id="snapshots-data">
          #{html_safe_json(data.to_json)}
          </div>
        HTML
        response = Rack::Response.new([], 200, headers)

        response.write <<~HTML
          <!DOCTYPE html>
          <html>
            <head>
              <title>Rack::MiniProfiler Snapshots</title>
            </head>
            <body class="mp-snapshots">
        HTML
        response.write(data_html)
        script = self.get_profile_script(env)
        response.write(script)
        response.write <<~HTML
            </body>
          </html>
        HTML
        response.finish
      end

      def serve_file(env, file_name:)
        resources_env = env.dup
        resources_env["PATH_INFO"] = file_name

        rack_file =
          Rack::Files.new(
            resources_root,
            "cache-control" => "max-age=#{cache_control_value}",
            "x-content-type-options" => "nosniff",
          )

        status, headers, body = rack_file.call(resources_env)
        unless headers.key?("x-content-type-options")
          headers = headers.merge("x-content-type-options" => "nosniff")
        end
        [status, headers, body]
      end

      LIVE_REPORT_ACTIONS = %w[agent results async-profile-memory].freeze
      AGENT_DETAILS = %w[summary default high].freeze
      RESULTS_VARY = "Accept, X-Requested-With"

      # Keep duplicates visible and reject invalid escapes/UTF-8 rather than scrubbing them.
      def report_query(query)
        params = Hash.new { |hash, key| hash[key] = [] }
        query
          .split("&")
          .each do |pair|
            key, _, value = pair.partition("=")
            key = URI.decode_www_form_component(key)
            value = URI.decode_www_form_component(value)
            return nil unless key.valid_encoding? && value.valid_encoding?
            params[key] << value
          end
        params
      rescue ArgumentError
        nil
      end

      def live_report(env, path)
        header = env["HTTP_X_RACK_MINI_PROFILER"]
        query = env["QUERY_STRING"].to_s
        return if header && !LIVE_REPORT_ACTIONS.include?(header)
        return unless query.valid_encoding? && query.encoding.ascii_compatible?
        # Only decode possible matches, including percent-encoded values.
        unless header || query.match?(/=(?:agent|results|async-profile-memory|[a-z-]{0,19}%)/)
          return
        end
        if env["REQUEST_METHOD"] == "HEAD" || path.start_with?(config.base_url_path) ||
             path == "/rack-mini-profiler/requests"
          return
        end

        params = report_query(query)
        return unless params
        actions = params[config.profile_parameter.to_s]
        action = header || actions.first
        return unless actions.empty? || actions == [action]
        return :results if action == "results"
        return :async_memory if action == "async-profile-memory"
        return unless action == "agent"

        details = params["agent_detail"]
        detail = env["HTTP_X_RACK_MINI_PROFILER_DETAIL"] || (details.first if details.size == 1)
        AGENT_DETAILS.include?(detail) ? detail : "default"
      end

      def report_passthrough?(env, status, headers, body)
        status.to_i == 101 || env["rack.hijack_io"] ||
          (body.respond_to?(:call) && !body.respond_to?(:each)) ||
          headers.keys.any? { |key| key.casecmp?("upgrade") || key.casecmp?("rack.hijack") }
      end

      def serve_results(env)
        request = Rack::Request.new(env)
        query = env["QUERY_STRING"].to_s
        unless request.get?
          has_format =
            query.b.split("&").any? { |pair| CGI.unescape(pair.partition("=").first) == "format" }
          return browser_results(request, env) unless has_format

          error = agent_error(405)
          error[1]["allow"] = "GET"
          error[2] = [] if request.head?
          return error
        end

        params = report_query(query)
        return agent_error(400) unless params
        if params.key?("format")
          formats = params["format"]
          return agent_error(400) unless formats.size == 1 && %w[md json].include?(formats.first)
          return read_agent_result(env, params, formats.first)
        end

        result =
          case env["HTTP_ACCEPT"].to_s.strip.downcase
          when "text/markdown"
            read_agent_result(env, params, "md")
          when "application/json"
            read_agent_result(env, params, "json")
          else
            browser_results(request, env)
          end
        result[1]["vary"] = RESULTS_VARY
        result
      end

      def read_agent_result(env, params, format)
        ids = params["id"]
        groups = params["group"]
        return agent_error(400) unless ids.size == 1 && ids.first.match?(/\A[A-Za-z0-9_-]{1,128}\z/)
        return agent_error(400) if groups.size > 1 || groups.first == ""

        if format == "md"
          details = params["detail"]
          detail = details.first || "default"
          return agent_error(400) if details.size > 1 || !AGENT_DETAILS.include?(detail)
        end

        id = ids.first
        group = groups.first
        return agent_error(404, SNAPSHOTS_UNAVAILABLE) if group && !@can_load_snapshot

        begin
          page = group ? @storage.load_snapshot(id, group) : @storage.load(id)
        rescue => e
          config.storage_failure&.call(e)
          return agent_error(503)
        end
        return agent_error(404) unless page
        return markdown_report(env, page, detail, id, group) if format == "md"

        [200, PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "application/json"), [page.to_json]]
      end

      def resource_path(env, endpoint, query)
        base = public_base_path(env)
        return unless base

        path = "#{base}#{endpoint}"
        return unless safe_root_relative_path?(path)

        "#{path}?#{URI.encode_www_form(query)}"
      end

      def result_path(env, id, group = nil, format = nil)
        query = { id: id }
        query[:format] = format if format
        query[:detail] = "high" if format == "md"
        query[:group] = group if group
        resource_path(env, "results", query)
      end

      def html_report(env, page)
        headers = REPORT_HEADERS.dup
        headers[Rack::CONTENT_TYPE] = "text/html; charset=utf-8"
        [200, headers, [generate_html(page, env, page.to_browser_json)]]
      end

      def markdown_report(env, page, detail, id, group = nil)
        require "mini_profiler/agent/report"
        more = result_path(env, id, group, "md") if id && detail != "high"
        report = Agent::Report.new(page, detail: detail, more: more)
        limit = config.agent_high_max_bytes
        body = report.body(max_bytes: limit)
        unless body
          url = result_path(env, id, group, "json") if id
          message = "Report exceeds #{limit} bytes."
          message += " Saved ID: #{id}." if id
          message += " Download #{url} to disk." if url && url.bytesize <= 2048
          return agent_error(422, "#{message} Raise agent_high_max_bytes to allow larger reports.")
        end

        headers = REPORT_HEADERS.dup
        headers[Rack::CONTENT_TYPE] = "text/markdown; charset=utf-8"
        [200, headers, body]
      end

      def agent_error(status, message = Rack::Utils::HTTP_STATUS_CODES.fetch(status))
        headers =
          PROFILER_HEADERS.merge(
            Rack::CONTENT_TYPE => "text/plain; charset=utf-8",
            "x-miniprofiler-report" => "error",
          )
        [status, headers, [message]]
      end

      def safe_request_params(request)
        request.params
      rescue Rack::QueryParser::InvalidParameterError,
             Rack::QueryParser::ParameterTypeError,
             Rack::QueryParser::ParamsTooDeepError,
             RangeError,
             EOFError
        nil
      rescue StandardError => e
        raise unless e.class.name&.start_with?("Rack::Multipart::")
        nil
      end

      def browser_results(request, env)
        headers = PROFILER_HEADERS.merge("vary" => RESULTS_VARY)
        params = safe_request_params(request)
        id = params["id"] if params
        group_name = params["group"] if params
        unless params && (id.nil? || String === id) && (group_name.nil? || String === group_name)
          return [
            400,
            headers.merge(Rack::CONTENT_TYPE => "text/plain; charset=utf-8"),
            ["Invalid request parameters."]
          ]
        end
        is_snapshot = group_name && group_name.size > 0
        if is_snapshot
          unless @can_load_snapshot
            return text_result(SNAPSHOTS_UNAVAILABLE, status: 404, headers: headers)
          end
          page_struct = @storage.load_snapshot(id, group_name)
        else
          page_struct = @storage.load(id)
        end
        if !page_struct && is_snapshot
          id = ERB::Util.html_escape(id)
          return 404, headers, ["Snapshot with id '#{id}' not found"]
        elsif !page_struct
          @storage.set_viewed(user(env), id)
          id = ERB::Util.html_escape(id)
          user_info = ERB::Util.html_escape(user(env))
          return 404, headers, ["Request not found: #{id} - user #{user_info}"]
        end
        # Shared links can be read by anyone with the ID, but only the profile's
        # owner may attach client timings and mark it viewed.
        if !page_struct[:has_user_viewed] && !is_snapshot &&
             TimerStruct::Page.owner(user(env)) == TimerStruct::Page.owner(page_struct[:user])
          page_struct[:client_timings] = TimerStruct::Client.init_from_form_data(env, page_struct)
          page_struct[:has_user_viewed] = true
          @storage.save(page_struct)
          @storage.set_viewed(user(env), id)
        end

        result_json = page_struct.to_browser_json
        if request.xhr?
          [200, headers.merge(Rack::CONTENT_TYPE => "application/json"), [result_json]]
        else
          # Otherwise give the HTML back
          html = generate_html(page_struct, env, result_json)
          [200, headers.merge(Rack::CONTENT_TYPE => "text/html"), [html]]
        end
      end

      def serve_flamegraphs(env)
        headers = PROFILER_HEADERS.dup
        return 405, headers.merge("allow" => "GET"), [] unless env["REQUEST_METHOD"] == "GET"
        unless @can_list_flamegraphs
          return(
            text_result(
              "This storage backend does not support flamegraph history.",
              status: 404,
              headers: headers,
            )
          )
        end

        params = report_query(env["QUERY_STRING"].to_s)
        unless params && params["q"].size <= 1
          return text_result("Invalid search query.", status: 400, headers: headers)
        end

        query = params["q"].first.to_s.strip
        owner = TimerStruct::Page.owner(user(env))
        begin
          rows = owner ? @storage.flamegraphs(owner) : []
        rescue => e
          config.storage_failure&.call(e)
          return text_result("Flamegraph history unavailable.", status: 503, headers: headers)
        end
        needle = query.downcase
        rows = rows.select { |row| row[:path].downcase.include?(needle) } unless needle.empty?
        headers[Rack::CONTENT_TYPE] = "text/html; charset=utf-8"
        [200, headers, [flamegraph_history(env, headers, rows, query)]]
      end

      def serve_flamegraph(env)
        request = Rack::Request.new(env)
        params = safe_request_params(request)
        id = params["id"] if params
        unless params && (id.nil? || String === id)
          return [
            400,
            PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "text/plain; charset=utf-8"),
            ["Invalid request parameters."]
          ]
        end
        page_struct = @storage.load(id)

        if !page_struct
          id = ERB::Util.html_escape(id)
          user_info = ERB::Util.html_escape(user(env))
          return 404, PROFILER_HEADERS.dup, ["Request not found: #{id} - user #{user_info}"]
        end

        if !page_struct[:flamegraph]
          return [
            404,
            PROFILER_HEADERS.dup,
            ["No flamegraph available for #{ERB::Util.html_escape(id)}"]
          ]
        end

        self.flamegraph(page_struct[:flamegraph], page_struct[:request_path], env)
      end

      def serve_profile_gc(env, client_settings)
        return tool_disabled_message(client_settings) if !advanced_debugging_enabled?

        discarded = false
        response =
          Rack::MiniProfiler::GCProfiler.new.profile_gc(
            @app,
            env,
            discard: -> { discarded = discard_profile? },
          )
        return client_settings.handle_cookie(response) if discarded
        unless response
          return(
            client_settings.handle_cookie(
              text_result(
                "GC or memory profiling is already in progress in this process.",
                status: 503,
              ),
            )
          )
        end

        status, headers, body = response
        client_settings.handle_cookie([status, headers.merge(REPORT_HEADERS), body])
      end

      def serve_memory(env)
        request = Rack::Request.new(env)
        unless request.get?
          return memory_error(405, headers: { "allow" => "GET" }, body: request.head? ? [] : nil)
        end
        unless advanced_debugging_enabled?
          return memory_error(403, Rack::MiniProfiler.advanced_tools_message)
        end

        params = report_query(env["QUERY_STRING"].to_s)
        return memory_error(400) unless params

        ids = params["id"]
        unless ids.size == 1 && ids.first.match?(/\A[A-Za-z0-9_-]{1,128}\z/)
          return memory_error(400)
        end

        owner = TimerStruct::Page.owner(user(env))
        return memory_error(404) unless owner

        begin
          page = @storage.load(ids.first)
        rescue => e
          config.storage_failure&.call(e)
          return memory_error(503)
        end
        return memory_error(404) unless page && owner == TimerStruct::Page.owner(page[:user])

        report = page[:memory_report]
        return memory_error(404) unless MemoryReport.valid?(report)

        [200, PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "text/plain; charset=utf-8"), [report]]
      end

      def serve_profile_memory(env, client_settings)
        return tool_disabled_message(client_settings) if !advanced_debugging_enabled?

        unless MemoryReport.available?
          message =
            "Please install the memory_profiler gem and require it: add gem 'memory_profiler' to your Gemfile"
          status, headers, body = @app.call(env)
          return client_settings.handle_cookie([status, headers, body]) if discard_profile?

          body.close if body.respond_to? :close
          return client_settings.handle_cookie(text_result(message, status: 500, headers: headers))
        end

        options = MemoryReport.options(env)
        unless options
          return(
            client_settings.handle_cookie(
              text_result("Invalid memory_profiler options.", status: 400),
            )
          )
        end

        unauthorized_response = nil
        begin
          report =
            MemoryReport.capture(options) do
              status, headers, body = @app.call(env)

              # The app decides authorization while handling the request.
              if discard_profile?
                unauthorized_response = [status, headers, body]
              else
                # Close inside the capture so request cleanup isn't reported as retained.
                body.close if body.respond_to?(:close)
              end
            end
        rescue StandardError
          # Report collection failed; an unauthorized request still gets its response.
          raise unless unauthorized_response
        end

        return client_settings.handle_cookie(unauthorized_response) if unauthorized_response

        unless report
          return(
            client_settings.handle_cookie(
              text_result("Memory profiling is already in progress in this process.", status: 503),
            )
          )
        end

        text = MemoryReport.format_sync(report)
        unless text
          return(
            client_settings.handle_cookie(
              text_result(
                "Memory report exceeds the output size limit. Lower memory_profiler_top or use " \
                  "memory_profiler_allow_files or memory_profiler_ignore_files to narrow the report.",
                status: 422,
              ),
            )
          )
        end

        client_settings.handle_cookie(text_result(text))
      end

      private

      def snapshot_rows(rows)
        rows.filter_map do |row|
          row = row.merge(url: yield(row))
          # Check the entire row (including nested custom fields) without rewriting
          # stored text or changing the keys used in links to valid snapshots.
          row.to_json
          row
        rescue JSON::GeneratorError, EncodingError
          nil
        end
      end

      def memory_error(
        status,
        message = Rack::Utils::HTTP_STATUS_CODES.fetch(status),
        headers: nil,
        body: nil
      )
        response_headers = PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "text/plain; charset=utf-8")
        response_headers.merge!(headers) if headers
        [status, response_headers, body || [message]]
      end
    end
  end
end
