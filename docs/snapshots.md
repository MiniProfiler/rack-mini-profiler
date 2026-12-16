# Sampling requests with snapshots

MiniProfiler samples one in N eligible requests, then sorts the saved profiles by duration so you can investigate the slowest. Sampling is off by default.

A request is eligible when `pre_authorize_cb` rejects it or when `:allow_authorized` requires a profiler cookie and the client has no valid one. Requests already being profiled for the badge never count. MiniProfiler skips excluded paths and profiler resources, and keeps only 2xx responses.

Use `MemoryStore` for one process or [RedisStore](production.md#choose-storage) across workers. Rails' default `FileStore` and `MemcacheStore` don't support snapshots. With either store, MiniProfiler hides the snapshots link and warns if you enable sampling.

```ruby
# Single-process Rails example: sample one in every 100 eligible requests.
config = Rack::MiniProfiler.config
config.storage_options = {} # Use MemoryStore defaults rather than a FileStore path.
config.storage = Rack::MiniProfiler::MemoryStore
config.snapshot_every_n_requests = 100
```

Open `/mini-profiler-resources/snapshots` as an [authorized viewer](production.md), substituting your configured `base_url_path` if different. Each row shows the slowest duration for an HTTP method and path. Rails uses `controller#action` instead of the path when possible. Select a group to see requests slowest first, then select an ID to inspect timings.

Local storage keeps up to 50 groups (`max_snapshot_groups`) with 15 snapshots each (`max_snapshots_per_group`), or 750 total by default.

## Why is the page empty?

Rails development normally profiles every request for the badge, even when `snapshot_every_n_requests = 1`. To try sampling locally:

1. Use a supported store, set `authorization_mode = :allow_authorized` and `snapshot_every_n_requests = 1`, then restart.
2. [Authorize your browser](production.md#authorize-application-requests). From a separate client without a profiler cookie, request an application page that returns 200.
3. Refresh the snapshots page in your browser. If transport is configured, look for the sample at the collector instead.

## Privacy and custom fields

All authorized viewers see the same snapshots. MiniProfiler strips query strings from the page and root timing names of new samples. By default, `snapshots_redact_sql_queries` also removes SQL text and parameters. Paths and custom fields can still contain secrets.

Add non-sensitive context during a request, for example in a Rails controller:

```ruby
after_action do
  Rack::MiniProfiler.add_snapshot_custom_field("signed_in", !!current_user)
end
```

Fields reset between requests. Fields hidden by `snapshot_hidden_custom_fields` are still stored and sent to the collector.

## Send snapshots to a collector

Set both options at boot. Each process caches transport settings on first use; restart processes after changes.

```ruby
config = Rack::MiniProfiler.config
config.snapshots_transport_destination_url = "https://collector.example.com/snapshots"
config.snapshots_transport_auth_key = ENV.fetch("SNAPSHOT_AUTH_KEY")
```

Use HTTPS. HTTP is accepted only on localhost or loopback unless `snapshots_transport_allow_http` is true, which risks exposing the secret and payload. The collector must reject missing or incorrect `Mini-Profiler-Transport-Auth` headers. Compare the value with the configured secret.

Each process buffers 100 samples in memory, dropping the oldest on overflow. Every 30 seconds it POSTs nonempty batches as JSON (`{"snapshots":[…]}`). Set `snapshots_transport_gzip_requests = true` for gzip compression. Return HTTP 200 on success. After `n` consecutive failures the interval grows to `30 + 2^n` seconds, capped at one hour. Success resets it.

[All guides](../README.md#documentation)
