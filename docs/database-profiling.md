# Database profiling

## Choosing how to capture SQL

### Plain Rack and Sinatra

By default, MiniProfiler doesn't patch `pg` or `mysql2` in a plain Rack app. Choose the driver patch and require the driver **before** anything loads `rack-mini-profiler`:

```ruby
# config.ru
ENV['RACK_MINI_PROFILER_PATCH'] = 'pg'
require 'pg'
require 'rack-mini-profiler'

use Rack::MiniProfiler
```

For MySQL, use `mysql2` in both lines. If `Bundler.require` runs first, set `require: false` on `rack-mini-profiler` in the Gemfile so the example controls when it loads.

### Rails

Rails normally uses `sql.active_record` notifications for SQL timings. Loading Sequel before MiniProfiler selects the Sequel patch instead. **Setting `RACK_MINI_PROFILER_PATCH` replaces automatic patch selection and skips the Active Record subscription.** For example, setting it to `mongo` alone drops Active Record timings.

To keep Active Record timings and add MongoDB, leave the variable unset and load the Mongo driver first:

```ruby
# Gemfile
gem 'mongo'
gem 'rack-mini-profiler'
```

MiniProfiler detects `Mongo::Server::Connection` separately from SQL adapters. If you need direct driver timings instead, set the full patch list before boot (for example, `RACK_MINI_PROFILER_PATCH='pg,mongo'`) and load both drivers before MiniProfiler.

Alternatively, `require: ['enable_rails_patches', 'rack-mini-profiler']` in the Gemfile enables automatic detection of loaded `pg` and `mysql2` drivers along with Rails method patches.

See the [bundled patches](../lib/patches/db) for available names. Set `RACK_MINI_PROFILER_PATCH='false'` to disable database patches and the SQL subscription. For patch conflicts, see [Troubleshooting](troubleshooting.md).

## Repeated timings and possible N+1 queries

The popup and shared results group consecutive leaf steps with the same name and parent. **books/_book ×50** shows the first start time and summed durations and counts. Expand it to inspect individual calls, including trivial ones. Don't add those rows to the total again. Groups containing SQL stay visible below the trivial threshold.

Click the hidden SQL count to reveal other trivial steps, the summary SQL count to see all statements, or a row's SQL count to highlight its queries.

**Possible N+1** flags at least five similar uncached SELECTs from one application call site, falling back to the timing path when no application frame is available. Click the warning to highlight those queries. Check the call site before changing the code: some repetitions are intentional. The check skips redacted SQL and queries marked as pipelined by the `pg` patch. Browser warnings and [Markdown reports](agent-reports.md) use the same detector and warning numbering; skipped oversized traces do not affect the raw capture.

## Round trips and PostgreSQL timing

The first line of the agent report distinguishes **logical round trips** from SQL and Redis command counts. The popup only shows round trips when they differ from the count. Each trip represents a client exchange. Uncached SQL normally counts as one trip; cache hits and known local SQLite calls count as zero. For local calls or additional statements in a batch, use `Rack::MiniProfiler.record_sql(sql, ms, round_trips: 0)`.

The direct `pg` patch includes asynchronous waits in `PG::Connection` result readers and `PG::Connection#block`, but not in application code or `PG::Result#stream_each*`.

In pipeline mode, consecutive sends on one connection count as one trip until the client reads results or explicitly waits. Sync markers and individual reads don't add trips. Active Record notifications don't expose pipeline boundaries.

Pipeline SQL timings measure client sends and result handling. MiniProfiler shows **PostgreSQL pipeline wait** separately because PostgreSQL can buffer multiple replies and libpq doesn't report server execution time per result. For per-statement server timings, use PostgreSQL duration logging (`log_min_duration_statement`).

## Redis

Add the middleware to the Redis client your application uses. Leave the profiler’s storage connection alone:

```ruby
require 'redis_client'
require 'mini_profiler/redis_middleware'
redis = RedisClient.config(middlewares: [Rack::MiniProfiler::RedisMiddleware]).new_client
```

Each successful call or nonempty pipeline counts as one exchange, including setup commands visible to the middleware. The middleware records counts and duration without storing arguments. If you already use `Rack::MiniProfiler.counter('redis')`, use one counter per exchange and pass `commands: n` for pipelines instead of enabling both.

## Rails cache

Rails apps get a **Rails cache** column with the number of cache calls and their duration. The summary shows how many keys were found, such as **8/10 Rails cache hits**. Hover over it for the total time, or over a row's count for that step's hits and misses. [Agent reports](agent-reports.md) include the same totals. This covers every `ActiveSupport::Cache` store, including fragment caching. There is nothing to configure.

- A `fetch` that misses counts as a read and a write. Time spent in its block belongs to the step, not the cache.
- `read_multi` and `write_multi` count as one call each, with a hit or miss for every key read.
- Rails times `fetch_multi` together with its block, so when keys are missing the read is counted without a duration.
- Cache time overlaps the SQL or Redis time of stores that use them. Don't add them together.
- Cache keys aren't recorded.

## Net::HTTP

MiniProfiler times outgoing `Net::HTTP` requests if the library is loaded before the profiler. Set `RACK_MINI_PROFILER_PATCH_NET_HTTP='false'` before boot to disable this patch.

## Community integrations

Use `Rack::MiniProfiler.step` for custom timings and `Rack::MiniProfiler.record_sql` for SQL summary rows. The [community wiki](https://github.com/MiniProfiler/rack-mini-profiler/wiki) has examples:

- [DynamoDB](https://github.com/MiniProfiler/rack-mini-profiler/wiki/Rails-Integration-for-DynamoDB-Profiling) (`aws-sdk-dynamodb`): one row per SDK call, including query pages and transactions, labeled with table, index, keys and expressions.
- [OpenSearch](https://github.com/MiniProfiler/rack-mini-profiler/wiki/Rails-Integration-for-OpenSearch-Profiling) (`opensearch-ruby`): searches, bulk requests and document operations labeled with index, query shape, hit count and response size.
- [Net::HTTP](https://github.com/MiniProfiler/rack-mini-profiler/wiki/Rails-Integration-for-more-insightful-Net:HTTP-Request-Profiling): replaces the built-in patch, labels requests by service, omits query strings and skips requests already recorded by the two integrations above.

These examples are maintained separately. Review and adapt them to your application.

[All guides](../README.md#documentation)
