# Flamegraphs

Add `gem 'stackprof'` to your Gemfile, bundle and restart. If your app doesn't automatically load gems, `require 'stackprof'`.

- To open the graph immediately instead of the app response, append `?pp=flamegraph` or send `X-Rack-Mini-Profiler: flamegraph`.
- To keep the response and save the graph, send `X-Rack-Mini-Profiler: async-flamegraph`. The URL form, `?pp=async-flamegraph`, also profiles subsequent requests whose `Referer` contains that parameter.

MiniProfiler skips SQL timings during sampling to keep the profiler's own work out of the graph. Use an ordinary profile to inspect individual queries.

## Read the graph

In the [playground](../README.md#try-it-locally), try `/books/sequential?pp=flamegraph` with [PostgreSQL running](../CONTRIBUTING.md#compare-postgresql-and-redis-round-trips). Without a database server, use `/test_flamegraph?pp=flamegraph`.

![Time Order view of a books request: PostgreSQL connection setup on the left, author queries on the right](images/flamegraph.png)

In **Time Order**, read from left to right to follow the request, and down to see what each method called. Here the playground opens a new connection on every request. On the left, follow `PG::Connection.connect_to_hosts` down to `IO#wait`. On the right, `Sample#pg_authors` calls `PG::Connection#exec_params` to fetch authors.

Wider frames account for more samples. In the default wall-clock mode that includes time waiting for I/O. Switch to **Left Heavy** to group repeated calls.

## Find a saved graph

Click **flamegraph** in the profile or open `X-MiniProfiler-Flamegraph-Path` on the same origin. After a redirect, check the original response.

Use **Flamegraph history** in the **•••** (more options) dialog or `/mini-profiler-resources/flamegraphs` to search by application path, excluding the mount prefix. History shows the newest 100 matches without query strings, scoped to your [user identity](production.md#identity-and-sharing). Anyone with the link and profiler access can open a graph.

`MemoryStore`, `FileStore` and `RedisStore` list saved async graphs until the profile expires. Direct responses and snapshots don't appear in history. Other stores still support direct links to saved graphs.

[All guides](../README.md#documentation)
