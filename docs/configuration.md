# Configuration

Set `Rack::MiniProfiler.config` at boot, before constructing the middleware. In Rails, use `config/initializers/mini_profiler.rb`:

```ruby
config = Rack::MiniProfiler.config
config.position = 'bottom-right'
config.start_hidden = true
config.backtrace_threshold_ms = 5
```

Defaults below are for plain Rack unless noted. See the [base configuration](../lib/mini_profiler/config.rb) and [Rails integration](../lib/mini_profiler_rails/railtie.rb).

## Requests and access

| Option | Default | Effect |
| --- | --- | --- |
| `enabled` | `true` | Enable interactive request profiling. `?pp=enable` cannot override `false`. Use `authorization_mode` to restrict access. |
| `authorization_mode` | `:allow_all` | Rails uses `:allow_authorized` outside development and test. Read [Production](production.md) before deploying. |
| `pre_authorize_cb` | Allow all except Rails test requests | Callable taking `env`. Return false to deny interactive access, including profiler resources. Sampling can still run. |
| `user_provider` | Request IP | Callable taking `env` and returning a [unique user identity](production.md#identity-and-sharing). |
| `skip_paths` | `nil` | Array of string prefixes or regexes. Rails initializes a list and may add asset paths. |
| `profile_parameter` | `'pp'` | Query parameter for commands. |
| `cookie_path` | `'/'` | Path for the profiler cookie. |
| `disable_caching` | `true` | Bypass [conditional caching](troubleshooting.md#caching-behaves-differently). |
| `suppress_encoding` | `nil` | Request identity encoding. Rails enables this when `Rack::Deflater` follows MiniProfiler. |
| `enable_advanced_debugging_tools` | `false` | Allow memory, GC and environment reports. **Off even in development**; these can expose secrets. |
| `on_profile_complete` | `nil` | Receive a [profile summary](#profile-completion-callback). |
| `logger` | `nil` | Logger for warnings and failures; Rails supplies `Rails.logger` when available. |

## Badge and assets

| Option | Default | Effect |
| --- | --- | --- |
| `auto_inject` | `true` | Insert the script into eligible HTML. Turn off for [header-only access](integrations.md#apis). |
| `position` | `'top-left'` | Also accepts `'top-right'`, `'bottom-left'` or `'bottom-right'`. |
| `html_container` | `'body'` | CSS selector for the profiler container's parent. |
| `css_variables` | `{}` | [Fit the badge to the page](#fitting-the-badge-to-the-page), e.g. below a fixed header. |
| `start_hidden` | `false` | Hide until toggled. Session preferences override this. |
| `toggle_shortcut` | `'alt+p'` | Keyboard shortcut, e.g. `'ctrl+shift+p'`. |
| `collapse_results` | `true` | Show a single badge; click to expand multiple requests. |
| `show_controls` | `false` | Keep the list expanded with controls. |
| `show_total_sql_count` | `false` | Include SQL (including cached) and Redis counts in the list and badge tooltip. |
| `max_traces_to_show` | `20` | Retain this many requests in the list: the page load and the most recent others. Totals include earlier requests. |
| `show_trivial` | `false` | Open the popup with **Show more** expanded: short timings and the **Total** column. |
| `show_children` | `false` | Same as `show_trivial`. |
| `enable_hotwire_turbo_drive_support` | `false` | Keep the badge across Turbo Drive navigations. |
| `base_url_path` | `'/mini-profiler-resources/'` | Path prefix for profiler resources. |
| `assets_url` | `nil` | [Override script and stylesheet URLs](integrations.md#rails-asset-pipeline). |
| `content_security_policy_nonce` | `nil` | String or callable taking `env, response_headers`. Falls back to the Rails or Secure Headers nonce. |
| `public_origin` | `nil` | Trusted origin for pages with a `<base>` tag. Without one, injection is skipped on these pages. |

For `public_origin`, use the exact browser origin (`'https://app.example'`), an array of allowed origins, or `->(env) { ... }` returning a trusted origin. Never echo untrusted host or forwarded headers.

### Fitting the badge to the page

`css_variables` sets CSS custom properties on the badge's container. They travel with the profiler script, so pages that don't show the profiler carry no extra CSS. Values can refer to the page's own custom properties.

```ruby
Rack::MiniProfiler.config.css_variables = {
  top_offset: "var(--header-height)", # keep a fixed header clear
  z_index: 999, # stay below the header's dropdowns
  badge_background: "var(--header-background)",
  badge_color: "var(--header-text)",
}
```

| Name | Default | Effect |
| --- | --- | --- |
| `top_offset` | `0px` | Space reserved at the top of the viewport. A top badge sits below it, and popups and the SQL view stay clear of it. |
| `z_index` | near the 32-bit maximum | Stacking order of the badge and everything it opens, apart from modal dialogs. |
| `badge_background` | `#fff` | Badge background. Hover and selected rows are tinted from it and the accent colour. |
| `badge_color` | `#1f2530` | Durations and other badge text. |
| `badge_muted_color` | `#6b7383` | Units, request names and counts. |
| `badge_border_color` | `#e3e6eb` | Row and edge borders. |
| `badge_accent_color` | `#4f6b9a` | Selected request bar and row tints. |

Unknown names raise `ArgumentError`.

## SQL and reports

| Option | Default | Effect |
| --- | --- | --- |
| `skip_schema_queries` | `false` | Skip schema queries where supported. Rails development and test: `true`. |
| `max_sql_param_length` | `0` | Disable bind capture. A positive integer truncates bind names and string values; `nil` captures without truncation. |
| `skip_sql_param_names` | See below | Replace matching named bind values with `nil`. |
| `default_backtrace_level` | `:normal` | Filter frames, collect none (`:none`) or keep all (`:full`). Session settings take precedence. |
| `backtrace_threshold_ms` | `0` | Minimum SQL duration for either filtered or full backtraces. |
| `backtrace_remove` | `nil` | String or regex to strip from frames before filtering. Rails strips the root directory prefix. |
| `backtrace_includes` | `nil` | Keep frames matching any listed regex. Rails keeps paths starting with `app`, `config`, `lib` or `test`, optionally after `/`. |
| `backtrace_ignores` | `nil` | Drop frames matching any listed regex. |
| `flamegraph_sample_rate` | `0.5` | Sampling interval in milliseconds for time-based modes. |
| `flamegraph_mode` | `:wall` | [StackProf sampling mode](https://github.com/tmm1/stackprof#all-options). |
| `flamegraph_ignore_gc` | `false` | Omit GC frames. |
| `agent_high_max_bytes` | `33554432` | Maximum uncompressed bytes for [detailed Markdown](agent-reports.md); must be a positive integer. |

The default name filter is `/passw|email|secret|token|_key|crypt|salt|certificate|otp|ssn|cvv|cvc/i`. It **doesn't protect positional binds, SQL literals or query strings**.

## Storage and snapshots

| Option | Default | Effect |
| --- | --- | --- |
| `storage` | `MemoryStore` | [Store class](production.md#choose-storage). Rails normally selects `FileStore`. |
| `storage_options` | `nil` | Store constructor options; Rails supplies a path for `FileStore`. Set a unique `prefix:` when sharing `RedisStore` or `MemcacheStore` across apps. |
| `storage_instance` | `nil` | Prebuilt store; otherwise the middleware constructs and caches one. |
| `storage_failure` | Warn if logger present | Callback taking the storage exception. |
| `snapshot_every_n_requests` | `-1` | Positive N samples one in N [eligible requests](snapshots.md). |
| `max_snapshot_groups` | `50` | Maximum groups retained. |
| `max_snapshots_per_group` | `15` | Maximum samples in each group. |
| `snapshot_hidden_custom_fields` | `[]` | Hide selected columns. The data is still saved. |
| `snapshots_redact_sql_queries` | `true` | Omit sampled SQL and binds, retaining backtraces and durations. |
| `snapshots_transport_destination_url` | `nil` | HTTPS [collector URL](snapshots.md#send-snapshots-to-a-collector); also requires a key. |
| `snapshots_transport_auth_key` | `nil` | Shared secret sent in `Mini-Profiler-Transport-Auth`. |
| `snapshots_transport_gzip_requests` | `false` | Compress outgoing batches. |
| `snapshots_transport_allow_http` | `false` | Permit cleartext transport beyond localhost and loopback. Avoid this for sensitive data. |

## Profile completion callback

Log slow requests without reading storage:

```ruby
Rack::MiniProfiler.config.on_profile_complete = lambda do |profile|
  next unless profile.duration_ms > 500

  Rails.logger.warn("#{profile.request_method} #{profile.name}: #{profile.duration_ms.round} ms, #{profile.sql_count} SQL calls")
end
```

The immutable summary also includes `id`, `status` and `sql_duration_ms`. `name` omits the query string, but paths can still contain sensitive data.

The callback runs once after the app returns, before storage or body streaming. It includes redirects, returned errors and direct `pp=results` and `pp=agent` reports with the original status. It excludes skipped, unauthorized or discarded requests, snapshots, profiler resources, memory reports and flamegraphs.

It runs synchronously on the request thread. Keep it brief or enqueue work. Exceptions are logged when possible and don't change the response.

[All guides](../README.md#documentation)
