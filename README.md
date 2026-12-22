# rack-mini-profiler

rack-mini-profiler shows you where a Rails or Rack request spends its time. Click the badge on a page to see which queries ran, where they came from and how long each part of the request took.

<img src="docs/images/books.png" width="605" alt="The /books timing panel flags 50 similar queries in books/_book out of 51 SQL calls.">

This page lists 50 books. It runs one query for the books, then looks up the author of each book separately. Loading the authors up front brings it down from **51 queries to 2**. [Try it locally](#try-it-locally) or [see the fix](#find-an-n1-query).

## Installation

> This README covers 6.0, currently in prerelease as `6.0.0.pre7`. For the latest stable gem, see the [5.0.2 README](https://github.com/MiniProfiler/rack-mini-profiler/blob/v5.0.2/README.md). You can [try the new features locally](#try-it-locally) or [check what changes when upgrading](docs/upgrading.md).

You'll need Ruby 3.3+ and Rack 2.2+. Each release supports only [maintained Ruby versions](https://www.ruby-lang.org/en/downloads/branches/).

Add the gem to your `Gemfile` and run `bundle install`:

```ruby
gem 'rack-mini-profiler'
```

To test the unreleased version in your app, use `gem 'rack-mini-profiler', github: 'MiniProfiler/rack-mini-profiler', branch: 'master'` instead.

### Rails

Restart your development server and open an HTML page. Look for the badge in the top-left corner. Rails reports controller, view, Active Record and cache timings automatically. You don't need Node.js or a separate profiling service.

[No badge?](docs/troubleshooting.md) · [Manual initialization](docs/integrations.md#rails-and-manual-initialization) · [Production setup](docs/production.md)

### Rack and Sinatra

For local development, add the middleware before `run` in `config.ru` or inside your Sinatra app:

```ruby
require 'rack-mini-profiler'
use Rack::MiniProfiler
```

Plain Rack allows everyone to profile by default. [Restrict access](docs/production.md) before deploying. For direct `pg` or `mysql2` timings, [select the driver patch](docs/database-profiling.md#plain-rack-and-sinatra) before loading the profiler.

## Try it locally

The playground uses an in-memory SQLite database. You can run it without changing your own app:

```sh
git clone https://github.com/MiniProfiler/rack-mini-profiler.git
cd rack-mini-profiler/website
bundle install
bundle exec rackup -o 127.0.0.1
```

Open <http://127.0.0.1:9292/books>. Keep the playground on localhost: it has advanced debugging tools enabled.

## Find an N+1 query

Click the badge, then **Possible N+1**. MiniProfiler highlights the repeated author lookups. The IDs change, but every backtrace points to the [same line inside the loop](website/sample.rb#L221).

<img src="docs/images/queries.png" width="605" alt="Two author lookups with different IDs, both from sample.rb:221.">

In a Rails app where the view calls `book.author.name` for each book, you can fix this in the controller:

```ruby
# Before: each book loads its author as the view renders
@books = Book.all

# After: fetch the books and their authors in two queries
@books = Book.preload(:author)
```

The [Sinatra example](website/sample.rb#L201-L228) does the same thing by hand. Open <http://127.0.0.1:9292/books/preloaded> and click the badge. The page still renders `books/_book` 50 times, but the author queries have disappeared from that row.

Check how much time the queries actually take. Here all 51 calls together took only 0.3 ms because SQLite runs in process. With a remote database, each lookup can also mean a network round trip.

## Explore a request

The badge shows server time in milliseconds. If the page makes Fetch or XHR requests, click the total to expand the list, then choose a request. **Self** excludes child steps. Click **Show more** to add steps under the trivial threshold and a **Total** column that includes child steps. With a request open, use ↑ and ↓ to move between requests and Esc to close it.

| Task | Shortcut |
| --- | --- |
| See all queries or just those for a step | Click the SQL count in the summary or on a row. |
| Open a saved API profile | Follow `X-MiniProfiler-Results-Path` from the response. |
| Return an HTML profile instead of the app response | `?pp=results` |
| Get a Markdown report | **Copy agent report** above the SQL queries, **more → Agent report** or `?pp=agent` |
| Sample the call stack | `?pp=flamegraph` with `stackprof` |
| Inspect allocations | `?pp=profile-memory` with `memory_profiler` and [advanced tools](docs/memory-profiling.md) |
| Toggle the badge | Alt+P (Option+P on macOS) |
| See all commands | **more → All commands** or `?pp=help` |

For a POST or redirect, open the saved profile from the original response in the same browser session. This won't replay the request. Adding a command to an application URL or clicking **Run report** for a GET sends a new request.

[API-only apps](docs/integrations.md#apis) can open `/rack-mini-profiler/requests` for a standalone badge.

## Agent reports

To share a profile in an issue or with a coding agent, open its SQL queries and click **Copy agent report**. The arrow next to the button offers Summary, Default and Full SQL. To read a report before copying it, choose **more → Agent report**. Here's part of the Default report from the screenshot above:

```text
GET /books 200 7.6ms | SQL 51x 0.3ms (0 round trips)

## Possible N+1s
- q2 50x 0.2ms max <0.1ms SELECT name FROM authors WHERE id = ?
  #1 in books/index > books/_book
    sample.rb:221 block (3 levels) in Sample#books_page
      :216 block (2 levels) in Sample#books_page
      :215 Array#map
      :215 block in Sample#books_page
      :214 Sample#books_page
      :231

## Timers (self/total ms)
- books/index > books/_book 50x 7.1/7.1 (SQL 50x 0.2ms)
- request 0.2/7.6
- Load books 0.1/0.1 (SQL 1x <0.1ms)
- books/index 0.1/7.2

## SQL
- q1 1x <0.1ms SELECT title, author_id FROM books ORDER BY id
  sample.rb:204 block in Sample#books_page > :203 Sample#books_page > :231
```

Timers are ranked by self time and show direct SQL plus any custom timing counts and durations. Those timings overlap self time and are never subtracted from it, so don't add them together.

Start the [demo server](#try-it-locally) with `bundle exec rackup -o 127.0.0.1` from `website/`, then compare the two pages in another terminal:

```sh
curl -i 'http://127.0.0.1:9292/books?pp=agent'
curl -i 'http://127.0.0.1:9292/books/preloaded?pp=agent'
```

MiniProfiler generates the report locally. Review it before sharing, especially if you download **Full SQL**. See [agent reports](docs/agent-reports.md) for saved profiles, JSON and safe downloads.

## Flamegraphs

Add `gem 'stackprof'` to your Gemfile, bundle and restart. Append `?pp=flamegraph` to a URL to see what Ruby was doing during the request.

<img src="docs/images/flamegraph.png" width="840" alt="PostgreSQL connection setup and I/O wait on the left, followed by the author queries on the right.">

In this [PostgreSQL example](CONTRIBUTING.md#compare-postgresql-and-redis-round-trips), the playground spends more time opening the connection than fetching the authors. [Read the graph or save one for later](docs/flamegraphs.md).

## Memory profiling

Add `gem 'memory_profiler'` and [enable advanced tools locally](docs/memory-profiling.md). Use `?pp=profile-memory` to see allocations by file, class and gem. To keep the app response, use `?pp=async-profile-memory` and open `X-MiniProfiler-Memory-Path` later. Both modes slow the request and can include allocations from other threads.

## Custom timings

Wrap a block to see it alongside rendering and SQL:

```ruby
recommendations = Rack::MiniProfiler.step('Build recommendations') do
  build_recommendations
end
```

To time instance and class methods in Rails, add an initializer:

```ruby
Rails.application.config.to_prepare do
  Rack::MiniProfiler.profile_method(User, :favorite_post)
  Rack::MiniProfiler.profile_singleton_method(User, :non_admins)
end
```

Use [`on_profile_complete`](docs/configuration.md#profile-completion-callback) to log slow requests without reading stored profiles.

<a name="access-control-in-non-development-environments"></a>

## Production

Profiles can expose SQL, request data and backtraces. Restrict access to trusted users and leave advanced debugging tools off.

Rails uses `:allow_authorized` outside development and test. Plain Rack defaults to `:allow_all`, so set `Rack::MiniProfiler.config.authorization_mode = :allow_authorized` yourself.

A controller callback decides which application profiles to keep. Requests for saved profiles bypass the controller, and the profiler cookie survives logout. [Check access on every request](docs/production.md#check-access-on-every-request) with `pre_authorize_cb` as well as authorizing application requests:

```ruby
# ApplicationController, after authentication
before_action do
  Rack::MiniProfiler.authorize_request if current_user&.admin?
end
```

Visit an authorized page to get the cookie, then reload to see the badge.

### Storage

Rails normally uses `FileStore`; plain Rack uses process-local `MemoryStore`. On multiple hosts, [configure shared storage](docs/production.md#choose-storage). To investigate occasional slow requests, [sample snapshots](docs/snapshots.md) with `MemoryStore` or `RedisStore`.

## Configuration

<a name="configuration-options"></a>

Set [configuration options](docs/configuration.md) at boot, for example in `config/initializers/mini_profiler.rb`:

```ruby
Rack::MiniProfiler.config.position = 'bottom-right'
Rack::MiniProfiler.config.show_total_sql_count = true
```

<a name="special-query-strings"></a>

### Session settings

Open **•••** (more options) to change profiling and SQL backtraces for future requests. Turn backtraces off to keep SQL timings without capturing stacks. **Normal** filters frames; **Full** keeps them all. Both respect `backtrace_threshold_ms`. When backtraces are off, you can also turn them on from the header of the SQL queries view.

Use `?pp=skip` for one request, `?pp=disable` for the session or `?pp=enable` to turn profiling back on. Session settings can't override `config.enabled = false`.

<a name="community-integrations"></a>

## Documentation

- [Frameworks, APIs and SPAs](docs/integrations.md): Rack, Sinatra, Hanami, Turbo and assets.
- [Database profiling](docs/database-profiling.md): driver patches, Redis and round trips. [Community recipes](docs/database-profiling.md#community-integrations) cover DynamoDB, OpenSearch and Net::HTTP.
- [Agent reports](docs/agent-reports.md): Markdown and JSON from the command line.
- [Flamegraphs](docs/flamegraphs.md) and [memory profiling](docs/memory-profiling.md): call stacks, allocations and GC.
- [Production](docs/production.md) and [snapshots](docs/snapshots.md): authorization, shared storage and sampling.
- [Configuration options](docs/configuration.md): defaults, backtrace filters, SQL binds and callbacks.
- [Troubleshooting](docs/troubleshooting.md): missing badge, caching, compression and patch conflicts.
- [Upgrade checklist](docs/upgrading.md) and [changelog](CHANGELOG.md).

## Contributing

[Develop the UI and run the tests](CONTRIBUTING.md). Please [report security issues privately](SECURITY.md).

## License

[MIT](LICENSE)
