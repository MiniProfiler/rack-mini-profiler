# frozen_string_literal: true

module Rack
  class MiniProfiler
    class ClientSettings
      COOKIE_NAME = "__profilin"

      # BACKTRACE_DEFAULT means "no override": use config.default_backtrace_level
      BACKTRACE_DEFAULT = nil
      BACKTRACE_FULL = 1
      BACKTRACE_NONE = 2
      BACKTRACE_NORMAL = 3

      BACKTRACE_LEVELS = {
        normal: BACKTRACE_NORMAL,
        none: BACKTRACE_NONE,
        full: BACKTRACE_FULL,
      }.freeze

      attr_accessor :disable_profiling
      attr_reader :backtrace_level

      def initialize(env, store, start)
        @env = env
        @request = nil
        @cookie =
          if (raw_cookie = env["HTTP_COOKIE"]) && raw_cookie.include?(COOKIE_NAME)
            @request = ::Rack::Request.new(env)
            @request.cookies[COOKIE_NAME]
          end
        @store = store
        @start = start
        @backtrace_level = nil
        # An absent dp flag already means enabled. Avoid rewriting an unchanged
        # cookie if a concurrent request has since saved different preferences.
        @orig_disable_profiling = @disable_profiling = false

        @allowed_tokens, @orig_auth_tokens = nil

        if @cookie
          @cookie
            .split(",")
            .map { |pair| pair.split("=") }
            .each do |k, v|
              @orig_disable_profiling = @disable_profiling = (v == "t") if k == "dp"
              @backtrace_level = v.to_i if k == "bt"
              @orig_auth_tokens = v.to_s.split("|") if k == "a"
            end
        end

        if !@backtrace_level.nil? && (@backtrace_level == 0 || @backtrace_level > BACKTRACE_NORMAL)
          @backtrace_level = nil
        end

        @orig_backtrace_level = @backtrace_level
      end

      def handle_cookie(result, preserve_cookie: false)
        status, headers, _body = result

        if MiniProfiler.config.authorization_required? && !MiniProfiler.request_authorized?
          # this is non-obvious, don't kill the profiling cookie on errors or short requests
          # this ensures that stuff that never reaches the rails stack does not kill profiling
          if @cookie && !preserve_cookie && status.to_i >= 200 && status.to_i < 300 &&
               ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - @start) > 0.1)
            discard_cookie!(headers)
          end
        else
          write!(headers)
        end

        result
      end

      def write!(headers, preserve_auth: false)
        backtrace_level = @backtrace_level
        tokens_changed = false
        if preserve_auth && @allowed_tokens && @orig_auth_tokens
          # A profiler page validated the cookie but did not run application
          # authorization. Never upgrade a rotating token to a newer one here.
          tokens = @allowed_tokens & @orig_auth_tokens
        elsif MiniProfiler.request_authorized? && MiniProfiler.config.authorization_required?
          tokens = @allowed_tokens ||= @store.allowed_tokens
          tokens_changed = !@orig_auth_tokens || ((tokens - @orig_auth_tokens).length > 0)
          # Keep opt-outs, but don't carry a verbose override into a new authorization.
          if !@backtrace_level_set && verbose_backtrace_override?(backtrace_level) &&
               tokens&.any? && !(@orig_auth_tokens && tokens.intersect?(@orig_auth_tokens))
            backtrace_level = BACKTRACE_DEFAULT
          end
        end

        if @orig_disable_profiling != @disable_profiling ||
             @orig_backtrace_level != backtrace_level || @cookie.nil? || tokens_changed
          settings = { "p" => "t" }
          settings["dp"] = "t" if @disable_profiling
          settings["bt"] = backtrace_level if backtrace_level
          settings["a"] = tokens.join("|") if tokens && !tokens.empty?
          settings_string = settings.map { |k, v| "#{k}=#{v}" }.join(",")
          cookie = { value: settings_string, path: MiniProfiler.config.cookie_path, httponly: true }
          cookie[:secure] = true if (@request ||= ::Rack::Request.new(@env)).ssl?
          cookie[:same_site] = "Lax"
          Rack::Utils.set_cookie_header!(headers, COOKIE_NAME, cookie)
        end
      end

      def discard_cookie!(headers)
        if @cookie
          Rack::Utils.delete_cookie_header!(
            headers,
            COOKIE_NAME,
            path: MiniProfiler.config.cookie_path,
          )
        end
      end

      def has_valid_cookie?
        valid_cookie = !@cookie.nil?

        if MiniProfiler.config.authorization_required? && valid_cookie
          begin
            @allowed_tokens ||= @store.allowed_tokens
          rescue => e
            if MiniProfiler.config.storage_failure != nil
              MiniProfiler.config.storage_failure.call(e)
            end
          end

          valid_cookie =
            @allowed_tokens && (Array === @orig_auth_tokens) &&
              ((@allowed_tokens & @orig_auth_tokens).length > 0)
        end

        valid_cookie
      end

      def disable_profiling?
        @disable_profiling
      end

      # Only overrides of the configured default are stored (and sent in the cookie)
      def backtrace_level=(level)
        @backtrace_level_set = true
        level = BACKTRACE_DEFAULT if level == default_backtrace_level
        @backtrace_level = level
      end

      def default_backtrace_level
        level = MiniProfiler.config.default_backtrace_level
        BACKTRACE_LEVELS.fetch(level && level.to_sym, BACKTRACE_NORMAL)
      end

      def effective_backtrace_level
        @backtrace_level || default_backtrace_level
      end

      def backtrace_full?
        effective_backtrace_level == BACKTRACE_FULL
      end

      def backtrace_normal?
        effective_backtrace_level == BACKTRACE_NORMAL
      end
      alias_method :backtrace_default?, :backtrace_normal?

      def backtrace_none?
        effective_backtrace_level == BACKTRACE_NONE
      end

      private

      def verbose_backtrace_override?(level)
        level && level != BACKTRACE_NONE &&
          (level == BACKTRACE_FULL || default_backtrace_level == BACKTRACE_NONE)
      end
    end
  end
end
