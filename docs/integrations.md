# Frameworks, APIs and single-page apps

## Rack, Sinatra and Hanami

In `config.ru`, put MiniProfiler before the application. This standalone example is for **local development**; plain Rack allows all users by default. [Restrict access](production.md) before exposing it to others.

```ruby
require 'rack-mini-profiler'

use Rack::MiniProfiler
run ->(_env) { [200, { Rack::CONTENT_TYPE => 'text/html' }, ['<html><body>Hello!</body></html>']] }
```

For Hanami, keep your existing `run` line instead of the lambda. For modular Sinatra, you can register the middleware inside the app instead:

```ruby
require 'sinatra/base'
require 'rack-mini-profiler'

class MyApp < Sinatra::Base
  use Rack::MiniProfiler
end
```

For [SQL timings in plain Rack](database-profiling.md#plain-rack-and-sinatra), select the `pg` or `mysql2` patch and require the driver before `rack-mini-profiler`.

## Rails and manual initialization

Rails loads MiniProfiler automatically. To defer loading until after other gems, use `gem 'rack-mini-profiler', require: false` and run:

```sh
bundle exec rails generate rack_mini_profiler:install
```

The generated `config/initializers/rack_mini_profiler.rb` wraps both `require` and `initialize!` in `if Rails.env.development?`. Keep `require: false` to avoid initializing twice.

For staging or production, include the gem in the deployed bundle and extend or remove the development guard. Rails requires authorization in those environments. Follow the [production setup](production.md) to call `Rack::MiniProfiler.authorize_request` for trusted users on each request and protect profiler resources.

## APIs

In the network inspector, open the original response's `X-MiniProfiler-Results-Path` on the same origin in the same session. This reads a saved profile, even for a POST or an error. `Rack::MiniProfiler.config.auto_inject = false` disables the badge and automatic result fetches without disabling this header.

For a new request, append `?pp=results` or send `X-Rack-Mini-Profiler: results`. The app runs once, including side effects. The HTML profile replaces the response and records the original status. Skipped, disabled, discarded or unauthorized requests still return the application response.

Open `/rack-mini-profiler/requests` for a standalone badge. Use the same identity and profiler cookie as your API calls. The viewer doesn't run controller callbacks; see [authorizing the viewer](production.md#check-access-on-every-request).

## Single-page navigation

When the app navigates to another route, reset the badge and totals:

```js
window.MiniProfiler?.pageTransition();
```

Requests still in flight, and results already downloading, still appear, so you can call this after the new route has loaded its data. To discard them too, pass `{ cancelPending: true }` before starting the next route's requests. For Turbo Drive, set `Rack::MiniProfiler.config.enable_hotwire_turbo_drive_support = true`.

If the app shell doesn't pass through the middleware, prefer the standalone viewer. To embed the badge for same-origin API calls, use the [current script template](../lib/html/profile_handler.js) as a reference. Here's a minimal ERB example for a trusted development shell, using the default resource path:

```erb
<% version = Rack::MiniProfiler::ASSET_VERSION %>
<script id="mini-profiler" src="/mini-profiler-resources/includes.js?v=<%= version %>"
        data-css-url="/mini-profiler-resources/includes.css?v=<%= version %>"
        data-path="/mini-profiler-resources/" data-authorized="true"
        data-collapse-results="true" data-snapshots-supported="false"
        data-flamegraphs-supported="true"></script>
```

Load it once, before your app starts fetching. The last two flags match Rails' default `FileStore`. Set `data-snapshots-supported="true"` for `MemoryStore` or `RedisStore`, and `data-flamegraphs-supported="false"` for `MemcacheStore`. Adjust the mount path and CSP nonce for your app. `data-authorized` only controls the UI. Enforce authorization on the server.

## Rails asset pipeline

By default the middleware serves the prebuilt UI. To use the pipeline:

```ruby
Rack::MiniProfiler.config.assets_url = ->(name, version, env) {
  ActionController::Base.helpers.asset_path(name)
}
```

The callback receives `rack-mini-profiler.js` or `rack-mini-profiler.css`, a 32-character asset version and the Rack environment. Return a root-relative or explicit HTTP(S) URL, or `nil`/`false` for the middleware default. Use a modern compressor such as Terser, not legacy Uglifier.

[All guides](../README.md#documentation)
