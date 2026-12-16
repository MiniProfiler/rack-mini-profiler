# frozen_string_literal: true

if ENV["RACK_MINI_PROFILER_PATCH_NET_HTTP"] != "false"
  if (defined?(Net) && defined?(Net::HTTP))
    if defined?(Rack::MINI_PROFILER_PREPEND_NET_HTTP_PATCH)
      module NetHTTPWithMiniProfiler
        def request(request, ...)
          return super unless Rack::MiniProfiler.current

          Rack::MiniProfiler.step("Net::HTTP #{request.method} #{request.path}") { super }
        end
      end
      Net::HTTP.prepend(NetHTTPWithMiniProfiler)
    else
      Net::HTTP.class_eval do
        def request_with_mini_profiler(request, ...)
          return request_without_mini_profiler(request, ...) unless Rack::MiniProfiler.current

          Rack::MiniProfiler.step("Net::HTTP #{request.method} #{request.path}") do
            request_without_mini_profiler(request, ...)
          end
        end
        alias request_without_mini_profiler request
        alias request request_with_mini_profiler
      end
    end
  end
end
