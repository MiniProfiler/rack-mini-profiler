# frozen_string_literal: true
require "uri"

module Rack
  class MiniProfiler
    module Views
      SAFE_ROOT_RELATIVE_PATH = %r{\A/(?!/)[A-Za-z0-9._~%@+/-]+\z}.freeze

      def resources_root
        @resources_root ||= ::File.expand_path("../../html", __FILE__)
      end

      def share_template
        @share_template ||=
          ERB.new(::File.read(::File.expand_path("../html/share.html", ::File.dirname(__FILE__))))
      end

      def profile_script_template
        @profile_script_template ||=
          ::File.read(
            ::File.expand_path("../html/profile_handler.js", ::File.dirname(__FILE__)),
          ).freeze
      end

      def get_csp_nonce(env, response_headers = {})
        configured_nonce = @config.content_security_policy_nonce
        if configured_nonce && !configured_nonce.is_a?(String)
          configured_nonce = configured_nonce.call(env, response_headers)
        end

        configured_nonce || env["action_dispatch.content_security_policy_nonce"] ||
          env["secure_headers_content_security_policy_nonce"] || ""
      end

      def html_safe_json(json)
        json.gsub(/[<>&\u2028\u2029]/) { |c| format('\\u%04x', c.ord) }
      end

      def generate_html(page_struct, env, result_json = page_struct.to_json)
        # double-assigning to suppress "assigned but unused variable" warnings
        # rubocop:disable Lint/UselessAssignment
        path = path = public_base_path(env).to_s
        version = version = MiniProfiler::ASSET_VERSION
        json = json = html_safe_json(result_json)
        includes = includes = get_profile_script(env, include_ids: false)
        name = name = ERB::Util.html_escape(page_struct[:name])
        duration = duration = page_struct.duration_ms.round(1).to_s
        # rubocop:enable Lint/UselessAssignment

        share_template.result(binding)
      end

      # get_profile_script returns script to be injected inside current html page
      # By default, profile_script is appended to the end of all html requests automatically.
      # Calling get_profile_script cancels automatic append for the current page
      # Use it when:
      # * you have disabled auto append behaviour throught :auto_inject => false flag
      # * you do not want script to be automatically appended for the current page. You can also call cancel_auto_inject
      def get_profile_script(
        env,
        response_headers = {},
        absolute_urls: false,
        include_ids: true,
        ids: nil
      )
        base_path = public_base_path(env)
        unless base_path
          @config.logger&.warn(
            "MiniProfiler skipped script injection due to invalid mount or base_url_path",
          )
          return +""
        end

        if absolute_urls
          origin = configured_origin(env)
          unless origin
            @config.logger&.warn(
              "MiniProfiler skipped script injection on a <base> page because config.public_origin is not configured or did not match",
            )
            return +""
          end
        end
        path = qualify_root_relative_url(base_path, origin)
        version = MiniProfiler::ASSET_VERSION
        if @config.assets_url
          url =
            safe_asset_url(@config.assets_url.call("rack-mini-profiler.js", version, env), origin)
          css_url =
            safe_asset_url(@config.assets_url.call("rack-mini-profiler.css", version, env), origin)
        end

        url = "#{path}includes.js?v=#{version}" if !url
        css_url = "#{path}includes.css?v=#{version}" if !css_url

        settings = {
          path: path,
          url: url,
          cssUrl: css_url,
          version: version,
          verticalPosition: @config.vertical_position,
          horizontalPosition: @config.horizontal_position,
          showTrivial: @config.show_trivial,
          showChildren: @config.show_children,
          maxTracesToShow: @config.max_traces_to_show,
          showControls: @config.show_controls,
          showTotalSqlCount: @config.show_total_sql_count,
          authorized: true,
          toggleShortcut: @config.toggle_shortcut,
          startHidden: @config.start_hidden,
          collapseResults: @config.collapse_results,
          htmlContainer: @config.html_container,
          flamegraphsSupported: @can_list_flamegraphs,
          snapshotsSupported: @can_list_snapshots,
          hiddenCustomFields: @config.snapshot_hidden_custom_fields.join(","),
          cspNonce: get_csp_nonce(env, response_headers),
          hotwireTurboDriveSupport: @config.enable_hotwire_turbo_drive_support,
          cssVariables: css_variables_json,
        }

        if include_ids && current && current.page_struct
          settings[:ids] = ids || ids_comma_separated(env)
          settings[:currentId] = current.page_struct[:id]
        else
          settings[:ids] = ""
          settings[:currentId] = ""
        end

        script =
          profile_script_template.gsub(/\{(\w+)\}/) do |match|
            key = $1.to_sym
            settings.key?(key) ? CGI.escapeHTML(settings[key].to_s) : match
          end

        current.inject_js = false if current
        script
      end

      BLANK_PAGE = <<~HTML
        <!DOCTYPE html>
        <html>
          <head>
            <title>Rack::MiniProfiler Requests</title>
          </head>
          <body>
          </body>
        </html>
      HTML
      def blank_page_html
        BLANK_PAGE
      end

      def make_link(postfix, env)
        query =
          env["QUERY_STRING"].to_s.sub(
            "#{@config.profile_parameter}=help",
            "#{@config.profile_parameter}=#{postfix}",
          )
        "#{CGI.escapeHTML(@config.profile_parameter.to_s)}=<a href='?#{CGI.escapeHTML(query)}'>#{postfix}</a>"
      end

      def flamegraph_history(env, headers, matches, query)
        @flamegraphs_template ||=
          ERB.new(::File.read(::File.join(resources_root, "flamegraphs.html")))
        css_url =
          safe_asset_url(
            config.assets_url&.call("rack-mini-profiler.css", MiniProfiler::ASSET_VERSION, env),
          )
        @flamegraphs_template.result_with_hash(
          rows: matches.max_by(100) { |row| row[:started_at] },
          total: matches.size,
          query: query,
          nonce: get_csp_nonce(env, headers),
          parameter: config.profile_parameter,
          css_url: css_url || "includes.css?v=#{MiniProfiler::ASSET_VERSION}",
        )
      end

      def flamegraph(graph, path, env)
        base_path = public_base_path(env)
        unless base_path
          headers =
            Actions::PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "text/plain; charset=utf-8")
          return 400, headers, ["Invalid mount path"]
        end

        headers = Actions::PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "text/html")
        iframe_src = "#{base_path}speedscope/index.html"
        csp_nonce = get_csp_nonce(env, headers)
        title = "Flamegraph for #{CGI.escape(path.to_s)}"

        html = <<~HTML
          <!DOCTYPE html>
          <html>
            <head>
              <title>Rack::MiniProfiler Flamegraph</title>
              <style>
                body { margin: 0; height: 100vh; }
                #speedscope-iframe { width: 100%; height: 100%; border: none; }
              </style>
            </head>
            <body>
              <script type="text/javascript" nonce="#{CGI.escapeHTML(csp_nonce.to_s)}">
                var graph = #{html_safe_json(JSON.generate(graph))};
                var json = JSON.stringify(graph);
                var blob = new Blob([json], { type: 'text/plain' });
                var objUrl = encodeURIComponent(URL.createObjectURL(blob));
                var iframe = document.createElement('IFRAME');
                iframe.setAttribute('id', 'speedscope-iframe');
                document.body.appendChild(iframe);
                var iframeUrl = #{html_safe_json(JSON.generate("#{iframe_src}#profileURL="))} + objUrl + '&title=' + #{html_safe_json(JSON.generate(title))};
                iframe.setAttribute('src', iframeUrl);
              </script>
            </body>
          </html>
        HTML
        [200, headers, [html]]
      end

      # Shared by the standalone help page and the in-page command reference.
      def help_commands
        {
          "help" => "Display this command reference.",
          "results" => "Show an interactive HTML profile instead of the app response.",
          "agent" =>
            "Return a Markdown profile instead of the app response (agent_detail=summary, default or high; high includes raw SQL).",
          "env" => "Display the Rack environment.",
          "skip" => "Skip profiling for this request.",
          "no-backtrace" => "Stop collecting SQL backtraces for this session.",
          "normal-backtrace" => "Collect filtered SQL backtraces.",
          "full-backtrace" => "Collect full SQL backtraces.",
          "disable" => "Disable profiling for this session.",
          "enable" => "Enable profiling for this session.",
          "profile-gc" => "Report garbage collection and ObjectSpace changes.",
          "profile-memory" => "Report allocations by location (requires memory_profiler).",
          "async-profile-memory" =>
            "Keep the app response and save an allocation report for this request (requires memory_profiler).",
          "flamegraph" => "Show sampled activity in a flamegraph (requires stackprof).",
          "async-flamegraph" =>
            "Store flamegraphs for this page and its AJAX requests for later viewing (requires stackprof).",
          "flamegraph&flamegraph_sample_rate=1" =>
            "Override the sampling interval in milliseconds.",
          "flamegraph&flamegraph_mode=cpu" =>
            "Choose the sampling mode: cpu, wall, object or custom.",
          "flamegraph&flamegraph_ignore_gc=true" => "Ignore garbage collection frames.",
          "flamegraph_embed" => "Show a flamegraph with embedded resources for intranet use.",
          "trace-exceptions" => "Show where the application raised exceptions.",
          "analyze-memory" => "Analyze heap usage.",
        }
      end

      def help(client_settings, env)
        active = {
          "no-backtrace" => client_settings.backtrace_none?,
          "normal-backtrace" => client_settings.backtrace_normal?,
          "full-backtrace" => client_settings.backtrace_full?,
        }
        commands =
          help_commands.map do |command, description|
            "#{make_link(command, env)} #{"(*) " if active[command]}: #{description}"
          end
        headers = Actions::PROFILER_HEADERS.merge(Rack::CONTENT_TYPE => "text/html")
        html = <<~HTML
          <!DOCTYPE html>
          <html>
            <head>
              <title>Rack::MiniProfiler Help</title>
            </head>
            <body>
              <pre style='line-height: 30px; font-size: 16px'>
                This is the help menu of the <a href='#{Rack::MiniProfiler::SOURCE_CODE_URI}'>rack-mini-profiler</a> gem, append the following to your query string for more options:

                #{commands.join("\n      ")}

                All features can also be accessed by adding the X-Rack-Mini-Profiler header to the request, with any of the values above (e.g. 'X-Rack-Mini-Profiler: flamegraph')
              </pre>
            </body>
          </html>
        HTML

        [200, headers, [html]]
      end

      def url_for_snapshots_group(group_name, env = nil)
        base = env ? public_base_path(env) : normalized_base_url_path
        return nil unless base

        qs = Rack::Utils.build_query({ group_name: group_name })
        "#{base}snapshots?#{qs}"
      end

      def url_for_snapshot(id, group_name, env = nil)
        base = env ? public_base_path(env) : normalized_base_url_path
        return nil unless base

        qs = Rack::Utils.build_query({ id: id, group: group_name })
        "#{base}results?#{qs}"
      end

      def safe_root_relative_path?(path)
        String === path && path.ascii_only? && path.match?(SAFE_ROOT_RELATIVE_PATH) &&
          !path.match?(%r{(?:\A|/)(?:\.|%2e){2}(?:/|\z)}i)
      end

      def safe_script_name(env)
        raw = env["RACK_MINI_PROFILER_ORIGINAL_SCRIPT_NAME"]
        return "" if raw.nil? || raw == "" || raw == "/"
        return nil unless String === raw

        mount = raw.sub(%r{/+\z}, "")
        mount if safe_root_relative_path?(mount)
      end

      def public_base_path(env)
        mount = safe_script_name(env)
        return nil unless mount

        base = normalized_base_url_path
        return nil unless base

        path = "#{mount}#{base}"
        path if safe_root_relative_path?(path)
      end

      private

      def css_variables_json
        variables = @config.css_variables
        return "" if variables.empty?
        JSON.generate(variables.to_h { |name, value| [name.to_s.tr("_", "-"), value] })
      end

      def normalized_base_url_path
        base = @config.base_url_path
        return nil unless String === base && !base.empty?

        base = base.end_with?("/") ? base : "#{base}/"
        base if safe_root_relative_path?(base)
      end

      def safe_asset_url(url, origin = nil)
        return nil unless String === url && !url.empty?
        return nil if url.match?(/[\x00-\x20\x7f\\]/)

        uri = URI.parse(url)
        if url.start_with?("/")
          return nil if url.start_with?("//") || !uri.scheme.nil? || !uri.host.nil?
          return qualify_root_relative_url(url, origin)
        end

        if (uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)) && uri.host && !uri.host.empty?
          return url
        end

        nil
      rescue URI::InvalidURIError
        nil
      end

      def qualify_root_relative_url(url, origin)
        return url unless origin && url.start_with?("/") && !url.start_with?("//")

        "#{origin}#{url}"
      end

      def configured_origin(env)
        configured = @config.public_origin
        case configured
        when String
          Config.normalize_origin(configured)
        when Array
          candidate = request_origin(env)
          if candidate &&
               configured.any? { |allowed| Config.normalize_origin(allowed) == candidate }
            candidate
          end
        else
          Config.normalize_origin(configured.call(env)) if configured.respond_to?(:call)
        end
      end

      def request_origin(env)
        request = Rack::Request.new(env)
        # Only let a trusted proxy supply the public origin of the injected script.
        unless request.trusted_proxy?(env["REMOTE_ADDR"].to_s)
          request =
            Rack::Request.new(
              env.slice("rack.url_scheme", "HTTPS", "HTTP_HOST", "SERVER_NAME", "SERVER_PORT"),
            )
        end
        Config.normalize_origin(request.base_url)
      end
    end
  end
end
