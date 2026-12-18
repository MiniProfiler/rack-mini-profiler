# frozen_string_literal: true

require "ipaddr"

module Rack
  class MiniProfiler
    class Config
      def self.attr_accessor(*vars)
        @attributes ||= []
        @attributes.concat vars
        super(*vars)
      end

      def self.attributes
        if superclass.respond_to?(:attributes)
          superclass.attributes + (@attributes || [])
        else
          (@attributes || [])
        end
      end

      def self.default
        new.instance_eval do
          @auto_inject = true # automatically inject on every html page
          @base_url_path = "/mini-profiler-resources/".dup
          @cookie_path = "/".dup
          @disable_caching = true
          # called prior to rack chain, to ensure we are allowed to profile
          @pre_authorize_cb = lambda { |env| true }

          # called after rack chain, to ensure we are REALLY allowed to profile
          @skip_schema_queries = false
          @storage = MiniProfiler::MemoryStore
          @user_provider = Proc.new { |env| Rack::Request.new(env).ip }
          @authorization_mode = :allow_all
          @backtrace_threshold_ms = 0
          @default_backtrace_level = :normal # :normal, :none or :full
          @flamegraph_sample_rate = 0.5
          @flamegraph_mode = :wall
          @flamegraph_ignore_gc = false
          @storage_failure =
            Proc.new do |exception|
              @logger.warn("MiniProfiler storage failure: #{exception.message}") if @logger
            end
          @enabled = true
          @agent_high_max_bytes = 32 * 1024 * 1024
          @on_profile_complete = nil
          @public_origin = nil
          @max_sql_param_length = 0 # disable sql parameter collection by default
          # Same substrings as Rails' default filter_parameters. Only bind names are
          # checked; positional binds, SQL literals and query strings are not filtered.
          @skip_sql_param_names =
            /passw|email|secret|token|_key|crypt|salt|certificate|otp|ssn|cvv|cvc/i
          @enable_advanced_debugging_tools = false
          @snapshot_every_n_requests = -1
          @max_snapshot_groups = 50
          @max_snapshots_per_group = 15

          # ui parameters
          @autorized = true
          @collapse_results = true
          @max_traces_to_show = 20
          @show_children = false
          @show_controls = false
          @show_trivial = false
          @show_total_sql_count = false
          @start_hidden = false
          @toggle_shortcut = "alt+p"
          @html_container = "body"
          @css_variables = {}.freeze
          @position = "top-left"
          @snapshot_hidden_custom_fields = []
          @snapshots_transport_destination_url = nil
          @snapshots_transport_auth_key = nil
          @snapshots_redact_sql_queries = true
          @snapshots_transport_gzip_requests = false
          @snapshots_transport_allow_http = false
          @enable_hotwire_turbo_drive_support = false

          @profile_parameter = "pp"

          self
        end
      end

      attr_accessor :authorization_mode,
                    :auto_inject,
                    :backtrace_ignores,
                    :backtrace_includes,
                    :backtrace_remove,
                    :backtrace_threshold_ms,
                    :default_backtrace_level,
                    :base_url_path,
                    :cookie_path,
                    :disable_caching,
                    :enabled,
                    :flamegraph_sample_rate,
                    :logger,
                    :pre_authorize_cb,
                    :skip_paths,
                    :skip_schema_queries,
                    :storage,
                    :storage_failure,
                    :storage_instance,
                    :storage_options,
                    :user_provider,
                    :enable_advanced_debugging_tools,
                    :skip_sql_param_names,
                    :suppress_encoding,
                    :max_sql_param_length,
                    :content_security_policy_nonce,
                    :enable_hotwire_turbo_drive_support,
                    :flamegraph_mode,
                    :flamegraph_ignore_gc,
                    :profile_parameter,
                    :agent_high_max_bytes,
                    :on_profile_complete,
                    :public_origin

      # ui accessors
      attr_accessor :collapse_results,
                    :max_traces_to_show,
                    :position,
                    :show_children,
                    :show_controls,
                    :show_trivial,
                    :show_total_sql_count,
                    :start_hidden,
                    :toggle_shortcut,
                    :html_container,
                    :css_variables

      # snapshot related config
      attr_accessor :snapshot_every_n_requests,
                    :max_snapshots_per_group,
                    :snapshot_hidden_custom_fields,
                    :snapshots_transport_destination_url,
                    :snapshots_transport_auth_key,
                    :snapshots_redact_sql_queries,
                    :snapshots_transport_gzip_requests,
                    :max_snapshot_groups,
                    :snapshots_transport_allow_http

      # Deprecated options
      attr_accessor :use_existing_jquery

      attr_reader :assets_url

      # redefined - since the accessor defines it first
      undef authorization_mode=
      def authorization_mode=(mode)
        case mode
        when :allow_all, "allow_all"
          @authorization_mode = :allow_all
        when :allow_authorized, "allow_authorized"
          @authorization_mode = :allow_authorized
        when :whitelist, "whitelist"
          warn "[DEPRECATION] `:whitelist` authorization mode is deprecated. Please use `:allow_authorized` instead."
          @authorization_mode = :allow_authorized
        else
          raise ArgumentError,
                "unknown authorization_mode #{mode.inspect}. Expected :allow_all or :allow_authorized"
        end
      end

      def authorization_required?
        authorization_mode != :allow_all
      end

      undef agent_high_max_bytes=
      def agent_high_max_bytes=(bytes)
        unless Integer === bytes && bytes > 0
          raise ArgumentError, "agent_high_max_bytes must be a positive integer"
        end
        @agent_high_max_bytes = bytes
      end

      ORIGIN_PATTERN = %r{\A(https?)://([a-z0-9._-]+|\[[a-f0-9:.]+\])(?::(\d+))?\z}i.freeze

      def self.normalize_origin(value)
        return nil unless String === value && value.ascii_only?

        match = ORIGIN_PATTERN.match(value)
        return nil unless match

        scheme = match[1].downcase
        host = match[2].downcase
        if host.start_with?("[")
          begin
            ip = IPAddr.new(host[1..-2])
            return nil unless ip.ipv6?
            host = "[#{ip}]"
          rescue IPAddr::InvalidAddressError
            return nil
          end
        elsif host.start_with?(".") || host.end_with?(".") || host.include?("..")
          return nil
        end

        port = match[3]
        if port
          port_num = port.to_i
          return nil unless port_num.between?(1, 65_535)
          port =
            (
              if (scheme == "http" && port_num == 80) || (scheme == "https" && port_num == 443)
                nil
              else
                port_num
              end
            )
        end
        (port ? "#{scheme}://#{host}:#{port}" : "#{scheme}://#{host}").freeze
      end

      undef on_profile_complete=
      def on_profile_complete=(callback)
        unless callback.nil? || callback.respond_to?(:call)
          raise ArgumentError, "on_profile_complete must be nil or callable"
        end
        @on_profile_complete = callback
      end

      undef public_origin=
      def public_origin=(origin)
        case origin
        when nil
          @public_origin = nil
        when String
          normalized = self.class.normalize_origin(origin)
          raise ArgumentError, "invalid public_origin #{origin.inspect}" unless normalized
          @public_origin = normalized
        when Array
          raise ArgumentError, "public_origin allowlist cannot be empty" if origin.empty?
          normalized =
            origin.map do |entry|
              self.class.normalize_origin(entry) ||
                raise(ArgumentError, "invalid public_origin #{entry.inspect}")
            end
          @public_origin = normalized.uniq.freeze
        else
          unless origin.respond_to?(:call)
            raise ArgumentError,
                  "public_origin must be nil, an origin string, an array of origins, or callable"
          end
          @public_origin = origin
        end
      end

      CSS_VARIABLES = %i[
        top_offset
        z_index
        badge_background
        badge_color
        badge_muted_color
        badge_border_color
        badge_accent_color
      ].freeze

      undef css_variables=
      def css_variables=(variables)
        variables = (variables || {}).to_h.transform_keys(&:to_sym)
        unknown = variables.keys - CSS_VARIABLES
        if unknown.any?
          raise ArgumentError,
                "unknown css_variables #{unknown.inspect}. Expected #{CSS_VARIABLES.join(", ")}"
        end
        @css_variables = variables.transform_values(&:to_s).freeze
      end

      def assets_url=(lmbda)
        Rack::MiniProfilerRails.create_engine if defined?(Rack::MiniProfilerRails)
        @assets_url = lmbda
      end

      def vertical_position
        position.include?("bottom") ? "bottom" : "top"
      end

      def horizontal_position
        position.include?("right") ? "right" : "left"
      end

      def merge!(config)
        return unless config

        if Hash === config
          attrs = self.class.attributes
          config.each do |k, v|
            key = :"#{k}"
            if attrs.include?(key)
              public_send(:"#{key}=", v)
            else
              instance_variable_set "@#{key}", v
            end
          end
        else
          self.class.attributes.each do |k|
            v = config.send(k)
            public_send(:"#{k}=", v) if v || (k == :authorization_mode && !v.nil?)
          end
        end
      end
    end
  end
end
