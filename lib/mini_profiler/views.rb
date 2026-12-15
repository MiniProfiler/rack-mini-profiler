# frozen_string_literal: true
module Rack
  class MiniProfiler
    module Views
      def resources_root
        @resources_root ||= ::File.expand_path("../../html", __FILE__)
      end

      def share_template
        @share_template ||= ERB.new(::File.read(::File.expand_path("../html/share.html", ::File.dirname(__FILE__))))
      end

      def get_csp_nonce(env, response_headers = {})
        configured_nonce = @config.content_security_policy_nonce
        if configured_nonce && !configured_nonce.is_a?(String)
          configured_nonce = configured_nonce.call(env, response_headers)
        end

        configured_nonce ||
          env["action_dispatch.content_security_policy_nonce"] ||
          env["secure_headers_content_security_policy_nonce"] ||
          ""
      end

      def html_safe_json(json)
        json.gsub(/[<>&\u2028\u2029]/) { |c| format('\\u%04x', c.ord) }
      end

      def generate_html(page_struct, env, result_json = page_struct.to_json)
        # double-assigning to suppress "assigned but unused variable" warnings
        path = path = "#{env['RACK_MINI_PROFILER_ORIGINAL_SCRIPT_NAME']}#{@config.base_url_path}"
        version = version = MiniProfiler::ASSET_VERSION
        json = json = html_safe_json(result_json)
        includes = includes = get_profile_script(env, include_ids: false)
        name = name = ERB::Util.html_escape(page_struct[:name])
        duration = duration = page_struct.duration_ms.round(1).to_s

        share_template.result(binding)
      end

      # get_profile_script returns script to be injected inside current html page
      # By default, profile_script is appended to the end of all html requests automatically.
      # Calling get_profile_script cancels automatic append for the current page
      # Use it when:
      # * you have disabled auto append behaviour throught :auto_inject => false flag
      # * you do not want script to be automatically appended for the current page. You can also call cancel_auto_inject
      def get_profile_script(env, response_headers = {}, absolute_urls: false, include_ids: true)
        if absolute_urls
          origin = request_origin(env)
          return +'' unless origin
        end
        path = qualify_root_relative_url(public_base_path(env), origin)
        version = MiniProfiler::ASSET_VERSION
        if @config.assets_url
          url = @config.assets_url.call('rack-mini-profiler.js', version, env)
          css_url = @config.assets_url.call('rack-mini-profiler.css', version, env)
          url = qualify_root_relative_url(url, origin) if url
          css_url = qualify_root_relative_url(css_url, origin) if css_url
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
         hiddenCustomFields: @config.snapshot_hidden_custom_fields.join(','),
         cspNonce: get_csp_nonce(env, response_headers),
         hotwireTurboDriveSupport: @config.enable_hotwire_turbo_drive_support,
        }

        if include_ids && current && current.page_struct
          settings[:ids]       = ids_comma_separated(env)
          settings[:currentId] = current.page_struct[:id]
        else
          settings[:ids]       = []
          settings[:currentId] = ""
        end

        # TODO : cache this snippet
        script = ::File.read(::File.expand_path('../html/profile_handler.js', ::File.dirname(__FILE__)))
        # replace the variables
        settings.each do |k, v|
          regex = Regexp.new("\\{#{k}\\}")
          script.gsub!(regex) { v.to_s }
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
        link = env["PATH_INFO"] + "?" + env["QUERY_STRING"].sub("#{@config.profile_parameter}=help", "#{@config.profile_parameter}=#{postfix}")
        "#{@config.profile_parameter}=<a href='#{ERB::Util.html_escape(link)}'>#{postfix}</a>"
      end

      def flamegraph_history(env, headers, matches, query)
        @flamegraphs_template ||= ERB.new(::File.read(::File.join(resources_root, 'flamegraphs.html')))
        css_url = config.assets_url&.call('rack-mini-profiler.css', MiniProfiler::ASSET_VERSION, env)
        @flamegraphs_template.result_with_hash(
          rows: matches.max_by(100) { |row| row[:started_at] }, total: matches.size, query: query,
          nonce: get_csp_nonce(env, headers), parameter: config.profile_parameter,
          css_url: css_url || "includes.css?v=#{MiniProfiler::ASSET_VERSION}"
        )
      end

      def flamegraph(graph, path, env)
        headers = { 'content-type' => 'text/html' }
        iframe_src = "#{public_base_path(env)}speedscope/index.html"
        csp_nonce = get_csp_nonce(env, headers)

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
              <script type="text/javascript" nonce="#{csp_nonce}">
                var graph = #{html_safe_json(JSON.generate(graph))};
                var json = JSON.stringify(graph);
                var blob = new Blob([json], { type: 'text/plain' });
                var objUrl = encodeURIComponent(URL.createObjectURL(blob));
                var iframe = document.createElement('IFRAME');
                iframe.setAttribute('id', 'speedscope-iframe');
                document.body.appendChild(iframe);
                var iframeUrl = '#{iframe_src}#profileURL=' + objUrl + '&title=' + 'Flamegraph for #{CGI.escape(path)}';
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
          'help' => 'Display this command reference.',
          'results' => 'Show an interactive HTML profile instead of the app response.',
          'agent' => 'Return a Markdown profile instead of the app response (agent_detail=summary, default or high; high includes raw SQL).',
          'env' => 'Display the Rack environment.',
          'skip' => 'Skip profiling for this request.',
          'no-backtrace' => 'Stop collecting SQL backtraces for this session.',
          'normal-backtrace' => 'Collect filtered SQL backtraces.',
          'full-backtrace' => 'Collect full SQL backtraces.',
          'disable' => 'Disable profiling for this session.',
          'enable' => 'Enable profiling for this session.',
          'profile-gc' => 'Report garbage collection and ObjectSpace changes.',
          'profile-memory' => 'Report allocations by location (requires memory_profiler).',
          'async-profile-memory' => 'Keep the app response and save an allocation report for this request (requires memory_profiler).',
          'flamegraph' => 'Show sampled activity in a flamegraph (requires stackprof).',
          'async-flamegraph' => 'Store flamegraphs for this page and its AJAX requests for later viewing (requires stackprof).',
          'flamegraph&flamegraph_sample_rate=1' => 'Override the sampling interval in milliseconds.',
          'flamegraph&flamegraph_mode=cpu' => 'Choose the sampling mode: cpu, wall, object or custom.',
          'flamegraph&flamegraph_ignore_gc=true' => 'Ignore garbage collection frames.',
          'flamegraph_embed' => 'Show a flamegraph with embedded resources for intranet use.',
          'trace-exceptions' => 'Show where the application raised exceptions.',
          'analyze-memory' => 'Analyze heap usage.'
        }
      end

      def help(client_settings, env)
        active = { 'no-backtrace' => client_settings.backtrace_none?,
                   'normal-backtrace' => client_settings.backtrace_normal?,
                   'full-backtrace' => client_settings.backtrace_full? }
        commands = help_commands.map do |command, description|
          "#{make_link(command, env)} #{'(*) ' if active[command]}: #{description}"
        end
        headers = { 'content-type' => 'text/html' }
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

      def url_for_snapshots_group(group_name)
        qs = Rack::Utils.build_query({ group_name: group_name })
        "/#{@config.base_url_path.gsub('/', '')}/snapshots?#{qs}"
      end

      def url_for_snapshot(id, group_name)
        qs = Rack::Utils.build_query({ id: id, group: group_name })
        "/#{@config.base_url_path.gsub('/', '')}/results?#{qs}"
      end

      def public_base_path(env)
        "#{env['RACK_MINI_PROFILER_ORIGINAL_SCRIPT_NAME']}#{@config.base_url_path}"
      end

      private

      def qualify_root_relative_url(url, origin)
        return url unless origin && url.start_with?('/') && !url.start_with?('//')

        "#{origin}#{url}"
      end

      def request_origin(env)
        request = Rack::Request.new(env)
        # Only let a trusted proxy supply the public origin of the injected script.
        unless request.trusted_proxy?(env['REMOTE_ADDR'].to_s)
          request = Rack::Request.new(env.slice('rack.url_scheme', 'HTTPS', 'HTTP_HOST', 'SERVER_NAME', 'SERVER_PORT'))
        end
        origin = request.base_url
        origin if origin.match?(%r{\Ahttps?://(?:[a-z0-9._-]+|\[[a-f0-9:.]+\])(?::\d+)?\z}i)
      end
    end
  end
end
