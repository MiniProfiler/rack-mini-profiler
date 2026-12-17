# Upgrading from 5.x to 6.0

See the [CHANGELOG](../CHANGELOG.md) for the full list. Before deploying:

- **Runtime:** use Ruby 3.3+ and Rack 2.2+. Each release supports only [maintained Ruby versions](https://www.ruby-lang.org/en/downloads/branches/).
- **Stored data:** `FileStore`, `RedisStore` and `MemcacheStore` now use JSON instead of Marshal. Plan for old links to stop working and users to need fresh authorization. There's no migration for old profiles, snapshots or tokens. Update any custom `Dalli::Client` to use `serializer: Rack::MiniProfiler::MemcacheStore::RawSerializer`.
- **Frontend:** the Preact UI replaces the HTML templates, `MiniProfiler.templates` and `vendor.js`. Check custom styles, script tags and [asset pipeline settings](integrations.md#rails-asset-pipeline). The current Vite build targets Chrome/Edge 111+, Firefox 114+ and Safari 16.4+. No Node.js runtime is required.
- **HTML with `<base>`:** configure a trusted [`public_origin`](configuration.md#badge-and-assets) or the badge won't appear. Check custom asset URLs and mount paths.
- **Snapshot transport:** switch your [collector](snapshots.md#send-snapshots-to-a-collector) to HTTPS. Remote HTTP destinations are disabled by default.
- **Access:** check [authorization](production.md) on application and profiler routes. Invalid modes raise `ArgumentError`. A session's `?pp=enable` no longer overrides `config.enabled = false`. Memory and GC reports require per-request authorization in `:allow_authorized` mode.
- **Custom integrations:** treat profile IDs as opaque strings. Remove calls to `TimerStruct::Client.init_instrumentation`, `TimerStruct::Client.instrument` and `Context#mpt_init`. If you capture binds, review the [expanded name filter](configuration.md#sql-and-reports). If you call `profile_method`'s generated aliases for methods ending in `?` or `!`, they are now `foo_with_mini_profiler?` and `foo_without_mini_profiler?`.
- **Snapshot sampling:** `RedisStore` now counts requests per process. Sampling stays one in `snapshot_every_n_requests` overall but is no longer exact across processes.

## Verify the deployment

During a rolling deploy, a worker running 5.x may not be able to read a profile written by a new worker, or vice versa. Coordinate the switch across workers sharing a store. Check the following once they're on the same version:

1. Visit an authorized page, reload it and confirm the badge opens. Check that a page which queries the database shows SQL.
2. Open **•••** (more options), follow **Share** and check that the saved result opens, including when another worker serves it.
3. Confirm an unauthorized browser can't open that link. Test again after logout in the original browser to verify [per-request access checks](production.md#check-access-on-every-request).
4. If you transport snapshots, check that a [sample from an eligible request](snapshots.md#why-is-the-page-empty) reaches the collector.

[All guides](../README.md#documentation)
