# Memory profiling

Use an isolated development process. Allocation tracing slows requests, can include allocations from other threads and can expose sensitive strings. Advanced tools are **off by default**, including in development. To enable locally in Rails:

```ruby
# config/initializers/mini_profiler.rb
Rack::MiniProfiler.config.enable_advanced_debugging_tools = true if Rails.env.development?
```

For allocation reports, add `gem 'memory_profiler'` to your development bundle and restart. Make sure the gem is loaded.

## Inspect allocations

- `?pp=profile-memory` replaces the response with allocations by gem, file and class, including string samples.
- `?pp=async-profile-memory` or `X-Rack-Mini-Profiler: async-profile-memory` preserves the application response. Click **memory** in the saved profile or open `X-MiniProfiler-Memory-Path` on the same origin. For redirects, check the original response.

Both modes profile just the current request while it runs. With `async-profile-memory`, you can read the report later without repeating the request. Saved reports omit string samples but include file and class names. They expire with the profile. To read one you need advanced tools enabled and the same [user identity](production.md#identity-and-sharing).

## Limit the output

Example: `?pp=profile-memory&memory_profiler_allow_files=active_record%7Capp&memory_profiler_top=20`

- `memory_profiler_allow_files` and `memory_profiler_ignore_files` include or exclude matching filenames. By default there are no filters. Patterns must be linear-time on CRuby and total at most 4,096 bytes including separators.
- `memory_profiler_top` limits rows per section (default 50; maximum 1,000 direct or 100 saved).

Direct reports return 400 for invalid options, 422 above 4 MiB or 503 if another GC or allocation capture holds the process-wide lock. Async requests keep the app response without a link if capture is unavailable, options are invalid, storage fails or the report exceeds 512 KiB.

## GC and heap reports without memory_profiler

Advanced tools also provide `?pp=analyze-memory` for ObjectSpace statistics and `?pp=profile-gc` for garbage collection. The latter shares the capture lock (503 when busy) and caps string statistics at 512 KiB.

[All guides](../README.md#documentation)
