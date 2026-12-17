# Profiling in production

A Rails controller can decide whether to keep a profile. Requests for saved profiles and the standalone viewer bypass the controller. In production, check access at both points:

1. Call `authorize_request` after authenticating the user in the application.
2. [Check access before MiniProfiler runs](#check-access-on-every-request), including on profiler URLs. Signing out of the application doesn't invalidate the profiler cookie.

Keep `enable_advanced_debugging_tools` off in production. Memory and environment reports can contain passwords.

## Authorize application requests

Rails uses `:allow_authorized` outside development and test. In plain Rack, the default is `:allow_all`, so set the mode explicitly at boot:

```ruby
Rack::MiniProfiler.config.authorization_mode = :allow_authorized
```

In `:allow_authorized`, MiniProfiler discards ordinary profiles unless the app authorizes that request. For example, in Rails:

```ruby
# ApplicationController
before_action do
  Rack::MiniProfiler.authorize_request if current_user&.admin?
end
```

Visit a page as an admin, then reload it. The first visit sets the `__profilin` cookie; the next request can show the badge. The cookie contains rotating tokens shared across users and checked against profiler storage. With `ActionController::Live`, authorize before the first stream write.

## Check access on every request

Use `pre_authorize_cb` to turn away unauthorized viewers before a capture starts or a saved profile is served. In Rails, MiniProfiler runs at the front of the middleware stack, before the usual cookie and session middleware. A Devise `current_user` from your controller won't be available there.

The example below assumes `MyApp::Authentication` independently verifies credentials (for example, a signed token) and sets `env["my_app.current_user"]`. Keep the controller callback above. If you rely on Rails sessions and can't verify the user this early, restrict access upstream, for example to a separate admin deployment behind an authenticating proxy. Never trust a user ID supplied by the browser.

```ruby
# Inside your Rails application class in config/application.rb
initializer "my_app.profiler_access", after: "rack_mini_profiler.configure_rails_initialization" do |app|
  app.middleware.insert_before Rack::MiniProfiler, MyApp::Authentication
  config = Rack::MiniProfiler.config
  previous = config.pre_authorize_cb
  config.pre_authorize_cb = lambda do |env|
    next false if previous && !previous.call(env)
    next false unless env["my_app.current_user"]&.admin?

    Rack::MiniProfiler.authorize_request if env["PATH_INFO"] == "/rack-mini-profiler/requests"
    true
  end
  config.user_provider = ->(env) { env["my_app.current_user"]&.id&.to_s }
end
```

The explicit call for `/rack-mini-profiler/requests` lets admins open the standalone API viewer on their first visit. Otherwise, visit an authorized application page first and use the same cookie and identity for both the API and viewer. Without authorization, your app handles the viewer URL and may return 404.

Requests rejected by `pre_authorize_cb` can still be [sampled](snapshots.md).

## Identity and sharing

`user_provider` defaults to the request IP. Prefer a stable, unique string per user, available even on profiler resource requests. It separates badge results, flamegraph history and memory reports. Only owners can attach browser timings or mark results viewed.

Any authorized viewer with a profile ID can open `results?id=…` or `flamegraph?id=…`. Treat share links and the `X-MiniProfiler-Ids` header as sensitive: profiles can include URLs, SQL, binds and backtraces.

## Choose storage

Rails defaults to `FileStore` under `tmp/miniprofiler` on one filesystem. Plain Rack defaults to process-local `MemoryStore`. Across workers or hosts, share profiles and tokens with `RedisStore` (`redis` gem) or `MemcacheStore` (`dalli` gem). Ordinary profiles in Redis expire after 24 hours by default.

```ruby
# config/initializers/mini_profiler.rb
if Rails.env.production?
  config = Rack::MiniProfiler.config
  config.storage_options = { url: ENV.fetch("REDIS_SERVER_URL"), prefix: "my_app" }
  config.storage = Rack::MiniProfiler::RedisStore
end
```

Set a unique `prefix:` in `storage_options` when sharing a Redis or Memcached instance across applications. Otherwise, apps share the default key prefix (`MPRedisStore` or `MPMemcacheStore`), which also shares profiler auth tokens, saved results, and snapshots across apps.

For Memcache, omit `client:` or construct your custom Dalli client with `serializer: Rack::MiniProfiler::MemcacheStore::RawSerializer`. Other Dalli serializers are rejected because flagged values may be decoded before the store reads them. For custom backends, implement `AbstractStore`.

[All guides](../README.md#documentation)
