# rack-mini-profiler backlog audit · 14 December 2026

**34 open issues, 1 open PR.** Recommendations only. No GitHub changes made.

Start with **8 closures** (34 → 26 issues), then check **4 likely resolutions** (potentially 22 left). The highest-value small changes are the `?pp=env` documentation correction and the two different snapshots problems. The only PR needs changes, not a merge.

| Issue queue | Count | Next action |
| --- | ---: | --- |
| Close now | 8 | Six shipped fixes, one answered question, one retired CI failure |
| Verify before closing | 4 | Three UI checks on master, one SQLite check |
| Small changes | 4 | Two docs/support replies, a test and a storage warning |
| Bugs to prioritize | 2 | Response corruption and authorization |
| Need a current example | 4 | Ask specific questions, then revisit in 30 days |
| Coordinate with agent reports | 3 | Keep one implementation thread; check two overlapping requests |
| Other feature decisions | 9 | Keep 3, offer recipes for 2, defer 4 |

Basis: all issue bodies and 130 comments, linked work, PR discussion and diff, [latest release v5.0.2](https://github.com/MiniProfiler/rack-mini-profiler/releases/tag/v5.0.2) and [master at 8c8be20](https://github.com/MiniProfiler/rack-mini-profiler/tree/8c8be20). [All 11 upstream CI jobs passed](https://github.com/MiniProfiler/rack-mini-profiler/actions/runs/49190981722) for that commit. This is a source and history audit, not fresh reproductions. The Preact UI and storage rewrite are **not in v5.0.2**. The local agent-report work is **not on master**.

## 1. Close now — suggested replies

These replies address the original report, not every related symptom mentioned later. For fixes, invite a new example on a current release if the same failure persists.

- [ ] [#647 — `?pp=env` default](https://github.com/MiniProfiler/rack-mini-profiler/issues/647) **Fixed in 5.0.0.** “Thanks for flagging this. [#645](https://github.com/MiniProfiler/rack-mini-profiler/pull/645) removed the Rails development override. Advanced debugging, including `pp=env`, is off by default unless explicitly enabled.” **Docs follow-up:** remove “Defaults to `true` in development” from the [README config row](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/README.md#L462); it contradicts the [default](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler/config.rb#L43).
- [ ] [#613 — Rails assets clear authorization](https://github.com/MiniProfiler/rack-mini-profiler/issues/613) **Fixed in 5.0.0.** “[#641](https://github.com/MiniProfiler/rack-mini-profiler/pull/641) preserves the authorization cookie for skipped requests, including slow assets. Please check that your asset prefix is covered by `skip_paths`.” [Regression test](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/spec/integration/mini_profiler_spec.rb#L646-L656).
- [ ] [#608 — Rack 3 rejects uppercase headers](https://github.com/MiniProfiler/rack-mini-profiler/issues/608) **Fixed in 4.0.0.** “[#628](https://github.com/MiniProfiler/rack-mini-profiler/pull/628) lowercased response headers. The [results endpoint](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler/actions.rb#L140-L148) now returns `content-type` for both JSON and HTML. Broader Rack::Lint coverage is tracked in #563.”
- [ ] [#489 — aborted fetch creates an unhandled rejection](https://github.com/MiniProfiler/rack-mini-profiler/issues/489) **Fixed in 5.0.0.** “The [shipped fix](https://github.com/MiniProfiler/rack-mini-profiler/commit/1d94d62) handles rejection on the profiler’s own promise chain and returns the original promise to your app. Application cancellation handling stays intact.” The proposed #490 was closed, not merged.
- [ ] [#482 — Turbo Drive loses the badge](https://github.com/MiniProfiler/rack-mini-profiler/issues/482) **Implemented; follow-up fix in 5.0.0.** “Enable `config.enable_hotwire_turbo_drive_support = true`. [#498](https://github.com/MiniProfiler/rack-mini-profiler/pull/498) added Drive support and [#631](https://github.com/MiniProfiler/rack-mini-profiler/pull/631) fixed disappearing badges after navigation. Please file a separate example for cumulative Streams or Frames timings if still reproducible.”
- [ ] [#25 — mounted engine breaks script path](https://github.com/MiniProfiler/rack-mini-profiler/issues/25) **Fixed and covered.** “[#133](https://github.com/MiniProfiler/rack-mini-profiler/pull/133) preserves the original `SCRIPT_NAME` before the engine changes it. We now have [separate tests for a mount prefix, Rails engine and Passenger](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/spec/integration/mini_profiler_spec.rb#L274-L314). If a combined setup still fails, please include the mount and the generated script path.”
- [ ] [#590 — forked child queries](https://github.com/MiniProfiler/rack-mini-profiler/issues/590) **Answered, not fixed.** “We don’t aggregate child-process work into the parent request after a fork. Thanks for confirming we can close the question.” The reporter explicitly agreed.
- [ ] [#565 — broken Codecov upload](https://github.com/MiniProfiler/rack-mini-profiler/issues/565) **Obsolete CI failure, not restored coverage.** “We [disabled the uploader](https://github.com/MiniProfiler/rack-mini-profiler/commit/5a980b7), and the current workflow no longer runs that failing step. Restoring hosted coverage would be a separate decision.” SimpleCov still runs locally; the Codecov gem and commented formatter remain.

## 2. Verify before closing

Use **master** for the first three. If confirmed, close against the Preact commit or next release, not as fixes in 5.0.2.

- [ ] [#476 — macOS Option+P](https://github.com/MiniProfiler/rack-mini-profiler/issues/476) **Likely fixed.** [Shortcut matching](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/frontend/options.js#L45-L59) now checks physical `KeyP` even if Option produces `π`. Test `altKey: true, key: 'π', code: 'KeyP'` outside a form and confirm on a Mac. The existing Ctrl+Alt+P test is not this case.
- [ ] [#458 — Share unreachable in tall popups](https://github.com/MiniProfiler/rack-mini-profiler/issues/458) **Likely addressed, different layout.** Share is still in the footer, but the [popup now scrolls within the viewport](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/frontend/includes.scss#L649-L697). Try a long partial tree on a short screen with the badge at both top and bottom. Close if Share is reachable.
- [ ] [#573 — identify requests on badges](https://github.com/MiniProfiler/rack-mini-profiler/issues/573) **Mostly addressed.** The [expanded list shows request names and compact badges have a title](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/frontend/profiler.jsx#L34-L48). Try a burst of requests. Close if that solves navigation; an always-visible compact controller label is still a distinct option.
- [ ] [#171 — SQLite bind values](https://github.com/MiniProfiler/rack-mini-profiler/issues/171) **Likely supported via Active Record.** Both the [notification subscriber](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler_rails/railtie.rb#L104-L120) and adapter patch pass binds. Collection [defaults to off](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler.rb#L98-L114). Test a prepared SQLite query with `max_sql_param_length = 50`, verify truncation and filtering, then document the opt-in if it works. This is not a claim about raw sqlite3 calls.

## 3. Small changes, in order

- [ ] [#576 — Redis “No snapshots exist”](https://github.com/MiniProfiler/rack-mini-profiler/issues/576) **Docs + reply.** `snapshot_every_n_requests = 1` means every *eligible* request. [Normal badge traffic bypasses sampling](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler.rb#L192-L203), as the [specs demonstrate](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/spec/integration/mini_profiler_spec.rb#L716-L743). Document a local check: under `:allow_authorized`, generate a non-skipped 2xx request without a valid profiling cookie, then inspect snapshots from an authorized session. Close if that works; otherwise ask for Redis/version details.
- [ ] [#470 — unsupported snapshots on FileStore](https://github.com/MiniProfiler/rack-mini-profiler/issues/470) **Small warning fix, not a new storage implementation.** Rails defaults to FileStore. FileStore and MemcacheStore inherit [unimplemented snapshot methods](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler/storage/abstract_store.rb#L44-L68). Explain supported stores (MemoryStore/RedisStore), guard the link and direct route, and handle unsupported sampling configuration. Test both supported and unsupported paths. [#535](https://github.com/MiniProfiler/rack-mini-profiler/issues/535) was already closed into this one. **Not a duplicate of #576.**
- [ ] [#563 — Rack::Lint coverage](https://github.com/MiniProfiler/rack-mini-profiler/issues/563) **Test only.** Wrap the profiler, not just the inner app, in `Rack::Lint` in integration specs. Exercise HTML injection and results JSON, consume/close the body, and run the existing Rack 2/3 matrix. No runtime setting. This prevents regressions like #608.
- [ ] [#120 — timezone question](https://github.com/MiniProfiler/rack-mini-profiler/issues/120) **Answer + close.** The server timestamp [uses UTC](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/frontend/format.js#L5-L9); there is no timezone setting. Document that. If local time is wanted, a browser-local tooltip is smaller than a timezone configuration API.

## 4. Bugs to prioritize

- [ ] [#533 — chunked HTML corruption](https://github.com/MiniProfiler/rack-mini-profiler/issues/533) **High impact, medium effort.** [Injection rewrites each body fragment](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler.rb#L458-L492). Reproduce with already-framed HTML and a separate plain enumerable body. Skip injection for pre-encoded chunks rather than changing bytes without updating lengths. Verify streaming and body close behavior. Don’t treat every enumerable as chunk-encoded.
- [ ] [#462 — built-in requests page in production](https://github.com/MiniProfiler/rack-mini-profiler/issues/462) **Authorization design, medium effort.** [No valid cookie bypasses dispatch](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler.rb#L192-L205); [the blank page bypasses controller authorization](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler.rb#L342-L358). Test first visit, valid cookie and expired cookie under `:allow_authorized`. Document an app-owned authenticated page as the interim path. Do not recommend `:allow_all` in production.

## 5. Ask for a current example

Give the reporter 30 days after asking, not after the original filing. If no example arrives, close as **needs reproduction**, with an invitation to reopen. Don’t mark these fixed.

- [ ] [#71 — POST results returns 404](https://github.com/MiniProfiler/rack-mini-profiler/issues/71) **Mixed reports.** Ask for current versions, storage, worker count, auth mode and a redacted response body. Distinguish [profiler “Request not found”](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler/actions.rb#L112-L132) from an app routing 404 and the separate 422 report. Neither #613 nor the unreleased storage rewrite proves all cases fixed.
- [ ] [#614 — non-Rails SQL missing](https://github.com/MiniProfiler/rack-mini-profiler/issues/614) **Configuration or bug.** Ask for a minimal `config.ru`, driver/load order and whether Active Record is present. Try the documented explicit `RACK_MINI_PROFILER_PATCH=pg` or `mysql2` as appropriate. [#617](https://github.com/MiniProfiler/rack-mini-profiler/pull/617) closed unmerged; removing the [driver gate](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/patches/sql_patches.rb#L30-L47) wholesale risks double recording under Rails.
- [ ] [#433 — ActionController::Live authorization](https://github.com/MiniProfiler/rack-mini-profiler/issues/433) **Thread boundary.** Ask for one current Rails Live action and a normal control under `:allow_authorized`. [Authorization uses `Thread.current`](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler.rb#L80-L90). Check whether the controller’s decision reaches the middleware and whether a subsequent normal request stays authorized. Not the chunk framing bug in #533.
- [ ] [#195 — cross-origin HTML `<base>`](https://github.com/MiniProfiler/rack-mini-profiler/issues/195) **Small browser fixture first.** Try a page with an external base using test origins. [The asset hook overrides JS/CSS](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler/views.rb#L47-L62), but [result requests also use the configured path](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/frontend/requests.js#L74-L80). Check all three destinations. If reproduced, keep open and resolve profiler endpoints against the app origin. Not the engine prefix issue in #25.

## 6. Coordinate three overlapping requests

**No confirmed duplicate pair among the 34 open issues.** Use #672 as the coordination point, not a reason to close the other two today.

- [ ] [#672 — agent reports](https://github.com/MiniProfiler/rack-mini-profiler/issues/672) **Active locally.** The local `docs/agent-reports.md` and implementation cover direct and saved reports. Link the eventual PR. Verify nested self vs total time, parent context, SQL grouping, output limits and access checks. Explain the Markdown/JSON decision in the thread.
- [ ] [#438 — SQL list for non-HTML requests](https://github.com/MiniProfiler/rack-mini-profiler/issues/438) **Potentially superseded by #672.** Check that a detailed report for a JSON endpoint shows individual queries, not just grouped totals. If it does, post the exact invocation and close as covered. Otherwise retain the SQL-only view request.
- [ ] [#377 — SPA without badge or manual ID copying](https://github.com/MiniProfiler/rack-mini-profiler/issues/377) **Partial overlap with #672.** `auto_inject = false` and the existing requests page help, but neither provides the requested one-step HTML results view. Try the direct report workflow; keep only the remaining browser experience if Markdown isn’t sufficient.

## 7. Other feature decisions

### Keep, with a bounded next step

- [ ] [#671 — async memory report](https://github.com/MiniProfiler/rack-mini-profiler/issues/671) **Medium.** Reply that there is no equivalent today: [profile-memory replaces the response](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler/actions.rb#L176-L202). Scope a separate opt-in that preserves the original response, returns a retrieval path and defines access, retention and size limits for sensitive reports.
- [ ] [#572 — search stored flamegraphs](https://github.com/MiniProfiler/rack-mini-profiler/issues/572) **Large.** Individual async graphs exist [by request ID](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler/actions.rb#L151-L167), not via a searchable index. Start with a bounded recent list scoped to the authorized viewer; decide expiry and store support before URL search.
- [ ] [#220 — capture the next POST from the badge](https://github.com/MiniProfiler/rack-mini-profiler/issues/220) **Medium.** A client can already request `X-Rack-Mini-Profiler: async-flamegraph` on the original POST and read the path on a profiled 2xx response. The [new UI only reruns GETs](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/frontend/more.jsx#L14-L19). Narrow this to arming one matching future request, never replaying a POST. #572 is about finding the graph afterward.

### Offer recipes, then close if no core integration is planned

- [ ] [#656 — DynamoDB, OpenSearch and HTTP](https://github.com/MiniProfiler/rack-mini-profiler/issues/656) **Community integrations.** Link the three contributed wiki examples from an integrations section after checking them. Document the existing Net::HTTP opt-out for double counting. Invite separate opt-in adapter PRs with tests rather than bundling three default patches.
- [ ] [#78 — Redis query tracking](https://github.com/MiniProfiler/rack-mini-profiler/issues/78) **Recipe first.** Show [`Rack::MiniProfiler.counter('redis') { … }`](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler/profiling_methods.rb#L137-L158) for authorized requests. Master displays recorded counts; neither that nor RedisStore instruments commands automatically. Keep only if someone will own a client adapter.

### Defer or close as not planned — maintainer decision, not a bug fix

- [ ] [#248 — memory per timing frame](https://github.com/MiniProfiler/rack-mini-profiler/issues/248) **Decline the proposed measurement.** Process-wide GC deltas include other concurrent work. Point to request memory reports; reconsider with a low-overhead attribution method. Not #671, which is about report delivery.
- [ ] [#138 — render parameter values](https://github.com/MiniProfiler/rack-mini-profiler/issues/138) **Decline default capture.** [Render subscribers use identifiers](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler_rails/railtie.rb#L91-L105), not arbitrary locals. Suggest explicit, non-sensitive step labels; require opt-in filtering and size limits for anything broader.
- [ ] [#392 — request completion callback](https://github.com/MiniProfiler/rack-mini-profiler/issues/392) **Defer.** Snapshot transport handles sampled exports, not every already-profiled request. Ask whether a custom store’s `save` hook suffices. Revisit a public callback only with clear completion, error and latency semantics.
- [ ] [#560 — display EXPLAIN plans](https://github.com/MiniProfiler/rack-mini-profiler/issues/560) **Defer.** [#315](https://github.com/MiniProfiler/rack-mini-profiler/pull/315) was a closed PostgreSQL prototype. Decide whether to display supplied plans or collect them; avoid automatically executing captured SQL. Master’s copy-SQL action offers a manual workflow.

## Open PR — request changes

- [ ] [#662 — optional rperf flamegraph backend](https://github.com/MiniProfiler/rack-mini-profiler/pull/662) **Blocked, not merge-ready.** Head `f348580`; GitHub reports conflicts with master, no check results and no formal reviews. Five discussion comments include an upstream warning about API stability. The screenshots show a demo, not compatibility coverage.

Suggested review message:

> I’d like to keep the backend change separate from CI, Rails environment detection, Memcache and screenshot changes. Please rebase onto current master and narrow the diff. Can we make the rperf frequency explicit in Hz rather than silently reusing StackProf’s millisecond interval? The query parser returns a string, so `match_data[1]` reads just the second character (`250` becomes `5`); please test the whole value. Ensure `Rperf.stop` runs if the app raises after a successful start.
>
> The spec’s top-level skip runs before `require 'rperf'` and also skips the missing-gem test. Please run that case unconditionally, exercise `:auto` with both backends, and verify weighted speedscope output for sync and async responses with a supported rperf version on Ruby 3.4+. Then rerun CI.

The same sample-rate indexing pattern is already in [master’s StackProf path](https://github.com/MiniProfiler/rack-mini-profiler/blob/8c8be20/lib/mini_profiler.rb#L296-L306); a small independent regression test and fix would benefit both backends.
