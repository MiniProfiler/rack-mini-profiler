# Troubleshooting

## The badge is missing

1. Restart the app server after installing MiniProfiler or changing its configuration.
2. Check `Rails.env` if you're using Rails. The [generated initializer](integrations.md#rails-and-manual-initialization) runs only in development, and Rails skips test requests by default.
3. Press **Alt+P** (**Option+P** on macOS) to show a hidden badge.
4. Append `?pp=enable` to the page URL to restore profiling for your session. This can't override `config.enabled = false`.
5. If authorization is required, [authorize the request](production.md#authorize-application-requests), then reload the page. The first visit can set the profiler cookie without showing the badge.
6. In the browser's Network panel, look for `X-MiniProfiler-Results-Path` on the page response. Open that path in the same session to inspect the saved profile. If the header is missing, check [setup](../README.md) and [skipped paths](configuration.md).

If you can open the profile, check how the HTML reaches the browser:

- **Injection:** `auto_inject` must be enabled. MiniProfiler looks for `</body>` or `</html>` in a `text/html` response. It skips XMLHttpRequests, redirects and errors. For manual setup, see [Integrations](integrations.md).
- **`<base>`:** A base tag can redirect even root-relative URLs. MiniProfiler skips injection without a trusted origin. Set `Rack::MiniProfiler.config.public_origin = 'https://app.example'` to your exact browser origin. Never echo untrusted host headers. See [Configuration](configuration.md) for allowlists and callables.
- **Chunking:** MiniProfiler skips injection when `Transfer-Encoding` is already set. Let the server handle chunking or, on Rack 2, put `use Rack::Chunked` before `use Rack::MiniProfiler`.
- **Compression:** Rails inserts MiniProfiler first, so a later `Rack::Deflater` compresses responses before injection. Unless you override `suppress_encoding`, Rails integration detects this order and requests `Accept-Encoding: identity`. Otherwise, place `Rack::Deflater` before MiniProfiler so compression happens after injection.

## Caching behaves differently

By default, `disable_caching` clears `If-Modified-Since` and `If-None-Match` to avoid bodyless 304 responses. MiniProfiler removes `ETag` and `Date`, sets private, no-store cache control and preserves the original policy in `X-MiniProfiler-Original-Cache-Control`. Set `Rack::MiniProfiler.config.disable_caching = false` to test normal caching. Keep personalized profiler output out of shared caches.

## `SystemStackError: stack level too deep`

Mixing method aliasing with `Module#prepend` on the same method can cause [recursion](https://bugs.ruby-lang.org/issues/11120). If another gem uses prepend, switch MiniProfiler from aliasing to prepend too. Choose the matching Gemfile line:

```ruby
# Net::HTTP#request
gem 'rack-mini-profiler', require: ['prepend_net_http_patch', 'rack-mini-profiler']

# PostgreSQL
gem 'rack-mini-profiler', require: ['prepend_pg_patch', 'rack-mini-profiler']

# mysql2 with peek-mysql2 on Rails 5+
gem 'rack-mini-profiler', require: ['prepend_mysql2_patch', 'rack-mini-profiler']
```

These flags only change **how enabled patches are applied**. Keep any existing `enable_rails_patches` before `'rack-mini-profiler'` or retain your [explicit patch list](database-profiling.md). If you require MiniProfiler manually, omit the final `'rack-mini-profiler'` from the array, for example `require: ['prepend_pg_patch']`.

[All guides](../README.md#documentation)
