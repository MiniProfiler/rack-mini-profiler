# Contributing to rack-mini-profiler

Please include a minimal reproduction and your Ruby, Rack, Rails and gem versions in bug reports. [Report security issues privately](SECURITY.md).

## Run the playground

Follow [Try it locally](README.md#try-it-locally) to start the Sinatra playground and compare `/books` with `/books/preloaded`. Append `?pp=agent` to see a Markdown report.

At <http://127.0.0.1:9292> the initial profile is a recorded Discourse page. The Fetch and XHR examples simulate SQL and Redis activity. Use `/test_flamegraph?pp=flamegraph` to sample recursive Fibonacci calls without a database server.

### Compare PostgreSQL and Redis round trips

With PostgreSQL running locally (default `dbname=postgres`), open `/books/sequential` and `/books/pipelined`. Both issue 51 read-only statements. Batching the author lookups reduces database round trips from 51 to 2. The example generates its own data and creates no tables.

To include Redis or choose a different PostgreSQL database, restart the server from `website/`:

```sh
BOOKS_PG_URL=postgresql:///postgres BOOKS_REDIS_URL=redis://127.0.0.1:6379/0 bundle exec rackup -o 127.0.0.1
```

Setting `BOOKS_REDIS_URL` adds 50 read-only `EXISTS` calls. Compare 50 round trips with a single pipeline, excluding connection setup.

## Work on the UI

Install Node.js 24 LTS (24.15+ for the locked jsdom version) and npm. To run Vite and the playground together, stop any standalone `rackup` process and run these commands from the repository root:

```sh
bundle install
BUNDLE_GEMFILE=website/Gemfile bundle install
bundle exec rake client_dev
```

Edit Preact, JavaScript and SCSS in `frontend/`, then refresh after each rebuild. For the watcher alone, run `npm ci` and `npm run dev`.

## Test and build

Run `bundle install` from the repository root. Use dedicated test instances of Redis and Memcached. **The Redis specs flush database 2.** The jsdom tests need neither service. From the repository root:

```sh
bundle exec rake lint
bundle exec rake spec
bundle exec rake client_test
```

Rake installs locked npm dependencies as needed. `bundle exec rake update_asset_version` builds once. Commit `lib/html/includes.js`, `lib/html/includes.css` and `lib/mini_profiler/asset_version.rb` with UI changes. `bundle exec rake build` rebuilds assets before packaging the gem in `pkg/`.
