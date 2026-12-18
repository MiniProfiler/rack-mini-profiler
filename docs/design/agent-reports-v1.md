# Agent reports for rack-mini-profiler

**v1 specification · [Issue #672](https://github.com/MiniProfiler/rack-mini-profiler/issues/672)**

Give a coding agent a cheap answer to “where should I look?” and a complete answer to
“what SQL actually ran?” for the **same request**. Generate Markdown deterministically
from the recorded page. No LLM, runtime tokenizer, new sampling or extra database calls.

A report is not a replacement for the app response in normal use. An agent can either
ask for a report **instead of** that response or retrieve one by ID after the fact.
Use the latter for a real browser interaction or a request whose response matters.

## Three ways to read one profile

| `detail` | Intended use | Approx. token budget | Hard limit on UTF-8 body, before compression |
| --- | --- | ---: | ---: |
| `summary` | Quick triage: totals, possible N+1 findings, top timers and SQL groups | 1,024 | 3,072 bytes (3 KiB) |
| `default` (omitted) | Investigate more possible N+1 evidence, caller chains, groups, query shapes and call sites | 8,192 | 24,576 bytes (24 KiB) |
| `high` | Detailed artifact; download and search locally | — | 32 MiB (33,554,432 bytes) by default |

Use roughly **three UTF-8 bytes per token** to set the two chat budgets (about 1k and
8k tokens). Enforce bytes, not tokens: there is no exact tokenizer, and actual token
counts vary by model, tokenizer and content.

The first line is identical across modes for the same capture. For repeated measurements,
read just that line. Both `summary` and `default` can include multiple lines of evidence.
`high` is **not** a larger top-N list. It covers every recorded SQL execution, even when the default report
omits its group. Never send `high` unless explicitly requested. Never upgrade implicitly
because the client is an XHR, accepts Markdown or requests a particular path.

The limits are ceilings, not quotas. Keep short reports short.
Only the detailed ceiling is configurable (`config.agent_high_max_bytes`, a positive
integer set by the operator). Clients cannot raise it. The existing full JSON format
has its own behavior; none of these limits apply to it.

### Fictional summary report

```text
GET /orders 200 482ms | SQL 52x 318ms (1 cached, 51 round trips) | Redis 3x 4ms (1 round trip)

## Possible N+1s
- q2 50x 305ms max 12ms SELECT … FROM users WHERE users.id = ?
  #1 in orders/index > orders/_row
    app/models/order.rb:18 customer > app/views/orders/_row.html.erb:8 (+1 chain)

## Timers (self/total ms)
- orders/index > orders/_row 50x 365/365 (SQL 50x 305ms)
- orders#index 62/464 (SQL 2x 13ms, Redis 3x 4ms)
- orders/index 37/402
- request 18/482

## SQL
- q1 1x 12ms SELECT … FROM orders WHERE account_id = ? ORDER BY created_at DESC LIMIT ?
  app/controllers/orders_controller.rb:7
- q3 1x 1ms (1 cached) SELECT … FROM accounts WHERE id = ?
  app/controllers/orders_controller.rb:9

More: /mini-profiler-resources/results?id=k7p2&format=md&detail=high
```

The useful evidence here is the possible N+1 and repeated lookup, where it came
from and how much of the partial's time is direct SQL. A possible N+1 is a hint, not
proof that it caused the slowdown: don't prescribe a fix or add self, SQL and Redis
time together.

### Fictional default report (excerpt from the same capture)

With more room, show the two caller chains behind the same lookup:

```text
## Possible N+1s
- q2 50x 305ms max 12ms SELECT users.id, users.username, users.avatar_id, users.last_seen_at FROM users WHERE users.id = ?
  #1 in orders/index > orders/_row
    48x app/models/order.rb:18 customer
      app/views/orders/_row.html.erb:8
    2x app/models/order.rb:18 customer
      app/helpers/orders_helper.rb:21
```

### Fictional detailed file (different, smaller request; complete)

```text
GET /books 200 38ms | SQL 3x 11ms (1 cached, 2 round trips)
SQL coverage: 3 events, 3 statements, 0 unavailable

## Timers (self/total ms)
- books#index 18/32 (SQL 1x 6ms)
- books/index > books/_book 2x 14/14 (SQL 2x 5ms)
- request 6/38
- books/index 0/14

## SQL groups
- q1 1x 6ms SELECT … FROM books ORDER BY title
- q2 2x 5ms max 4ms (1 cached) SELECT … FROM authors WHERE id = ?

## SQL events
### SQL 1 q1 | +3ms 6ms | books#index
At: app/controllers/books_controller.rb:7

    SELECT "books"."id", "books"."title", "books"."author_id"
    FROM "books" ORDER BY "books"."title"

### SQL 2 q2 | +20ms 4ms | books/index > books/_book
At: app/views/books/_book.html.erb:8
At: app/views/books/index.html.erb:3

    SELECT "authors".* FROM "authors" WHERE "authors"."id" = 17

### SQL 3 q2 | +26ms 1ms cached | books/index > books/_book
At: app/views/books/_book.html.erb:8
At: app/views/books/index.html.erb:3

    SELECT "authors".* FROM "authors" WHERE "authors"."id" = 17
```

## Request contract

| Target | Selector | Fidelity |
| --- | --- | --- |
| Application URL | `?pp=agent` | `&agent_detail=summary` or `&agent_detail=high` |
| Application URL, including APIs | `X-Rack-Mini-Profiler: agent` | `X-Rack-Mini-Profiler-Detail: summary` or `high` |
| Stored result | `GET /mini-profiler-resources/results?id=k7p2&format=md` | `&detail=summary` or `&detail=high` |
| Same stored result | `GET …/results?id=k7p2` with `Accept: text/markdown` | Same `detail` query parameter |

All detail selectors accept exactly `summary`, `default` or `high` (lowercase).
Omission means `default`. Parse query selectors as decoded name/value pairs preserving
repeated keys; don't use `request.params` to decide between actions or formats.

### Application URLs

- Substitute `config.profile_parameter` for `pp`; `agent_detail` stays fixed. Prefer
  headers: they leave the URL and app parameters alone. Don't read the application
  request body to select a mode. `Accept` or a detail option alone cannot activate it.
- Match the decoded key and value exactly, not the existing substring regex.
  `?otherpp=agent`, `?pp=agentic` and a value containing `pp=agent` must not activate it.
  Require at least one action selector (header or query), all present selectors equal
  to `agent`, and at most one query action key. Identical header and query are OK.
  Conflicting actions (even unknown ones) or malformed selectors mean no agent
  substitution: keep the existing middleware flow. Resolve once before legacy matching.
  When agent wins, ignore legacy substring matches (including `other_pp=help`) and
  inherited async flamegraph `Referer` triggers. Keep every normal skip, disabled and
  authorization gate. Exclude resource URLs and `/rack-mini-profiler/requests`.
- Only `agent_detail` is read on app URLs; `detail` belongs to the app. Header detail
  wins over query detail. An unknown, empty or repeated selector at the winning level
  falls back to `default`, never to `high`.

### Stored results

Use the original mount prefix and `config.base_url_path` in place of the example
resource path. Only GET opts in to the new read path. Other verbs with a `format`
query selector get 405 (`Allow: GET`, no body for HEAD). Without `format`, non-GETs
retain existing behavior, including the browser's **XHR POST** with
`Accept: application/json` that saves client timings and marks the page viewed.

1. `format=md` or `format=json` wins over headers. Unknown or repeated format: 400.
   Otherwise on GET, accept a single explicit `text/markdown` or `application/json`
   media type (case-insensitive). For lists, parameters, wildcards and other values
   keep the XHR JSON / HTML fallback. Include `Vary: Accept, X-Requested-With` on negotiated GETs.
2. For explicit Markdown/JSON GETs require one `id` matching `[A-Za-z0-9_-]{1,128}`
   in full. Permit one optional nonempty `group` for snapshots under existing access
   controls. Reject malformed encoding or invalid selectors with 400. `detail` applies
   only to Markdown; invalid or repeated values there get 400. Ignore the app detail
   header. Never re-run the app to satisfy a read.
3. These reads never call `set_viewed` (even on a miss), change `has_user_viewed`, set
   client timings, re-save or enqueue an ID. Return 404 for expired/missing records;
   on storage exceptions call the configured failure handler and return 503. Explicit
   JSON returns the existing page JSON, **not** JSON wrapping Markdown; use `no-store`,
   `nosniff` and no Markdown report marker.
   JSON may include captured binds and other sensitive fields absent from Markdown.

### Response contract (live and stored)

Successful Markdown reports return **HTTP 200**, `content-type: text/markdown; charset=utf-8`,
`cache-control: no-store`, `x-miniprofiler-report: 1` and `x-content-type-options: nosniff`.
Report errors (400/404/405/422/503) use short `text/plain; charset=utf-8`, `no-store`,
`nosniff`, `x-miniprofiler-report: error` (never `1`) and no application body. Don't
reflect unvalidated input, user information, SQL or exception messages in errors.
Report responses set `Referrer-Policy: no-referrer` and `X-Frame-Options: SAMEORIGIN`.

### Live request lifecycle

1. Keep existing skip paths, pre-authorization, authorization cookie, enabled state,
   post-app authorization and discard checks. A declined request behaves as today:
   **it may return the full application response**, not a report. Never bypass the app
   to manufacture a report or change the session's profiling/backtrace preferences.
2. Execute the application once, with its normal side effects. Propagate exceptions as
   today. HEAD follows the normal non-agent path. For upgrade/hijack (status 101,
   case-insensitive `Upgrade` or `rack.hijack` response header, or `env['rack.hijack_io']`)
   or Rack 3 callable-only streaming bodies (`call` without `each`), pass through
   the original triple untouched: no report, injection, body close or header edits.
   Time through `app.call`, not deferred body iteration. Before saving ordinary, agent
   and snapshot pages set `page[:response_status] = status.to_i` (additive JSON field).
   Stop the root timer before report work. When replacing the response, close the
   original closeable body exactly once without enumerating it, even on failure.
3. Save the normal page, not the Markdown. For agent actions skip `set_unviewed`, badge
   injection and the unviewed-ID list. On save failure invoke the existing failure
   handler, still render from the live page, but omit the ID and follow-up URL. Keep
   report rendering outside the storage rescue. A successful save doesn't guarantee
   the page won't expire or be evicted before the next request. Store limits (notably
   Memcached item sizes) can be much smaller than the high report limit.
4. Show the actual app status in the headline, even for 302, 404 or 500. Send fresh
   report headers with normal profiler cookie handling; don't forward application
   headers such as `location`, `set-cookie`, `content-length` or `content-encoding`.
5. Expose the single saved ID in `x-miniprofiler-agent-id` on direct reports, including
   `summary` and overflow errors. Don't emit `x-miniprofiler-ids`: `frontend/requests.js`
   observes this header and would add agent requests to the browser badge. For ordinary
   profiled responses the first ID in that existing header identifies the current page.
   End a stored or saved `summary` or `default` report with a same-origin `More:` path to `high`,
   encoding ID and optional group. Join the mount and resource path with one slash;
   require exactly one leading `/`, never `//`, backslashes or an origin from Host.
   Don't copy the app query or clip the path; omit it if unsafe or too long.

## What to measure and show

Use one read-only traversal for both `TimerStruct` objects and restored nested hashes.
Read via `[:key]`, normalize custom type keys to strings and do not mutate the captured
page. Use a stable traversal order (parent before children, array order within a node)
for ties. Use unrounded values for sorting and summing; display milliseconds to at most
one decimal place, omit trailing `.0`, and show positive sub-0.1ms durations as `<0.1`.

### Headline

- `request_method`, `request_path` without query or fragment, `response_status` and
  `page[:root][:duration_milliseconds]` (the top-level duration can be zero). Never
  use `page[:name]` or the raw root name: they can include the entire URL. Use `?` for
  missing method, path or status. Omit unknown cache counts. Don't include redirect
  destinations or raw headers. Clip unusual methods to 16 bytes.
- Use page totals: SQL count including cache hits, elapsed SQL time, cached count when
  nonzero. Show `SQL 0x` for no recorded events; this isn't proof no DB calls ran.
  Include recorded DB and Redis round trips (logical client exchanges, not packets).
  Cached or local SQL may add zero trips, and a pipeline can carry many commands in
  one trip. Omit unknown counts for old profiles. Reserve space for Redis when trips
  are known, then list other custom types by descending duration with count and time.
  Fit required totals before clipping the path and dropping excess custom types (`+N types`).
  No synthetic render total: render timers may nest and aren't a distinct Rack metric.
- The headline uses page totals only. Cap it at **512 bytes including LF** in every
  mode, counted against the report budget. Put the ranked timer and SQL groups below it.

### Timers and custom timing types

- Include the root as `request`. Strip query strings and fragments from `Net::HTTP`
  timer names before grouping. Group by the full ancestor chain of original timer
  names, not merely the leaf. Preserve distinct paths even when their displayed names
  coincide. Strip `Executing: `, `Executing action: ` and `Rendering: ` for display;
  retain prefixes on collisions and keep template extensions if present. Show context
  and aggregate count, self, inclusive total, direct SQL and custom timing counts and
  durations across repetitions. Read custom counts and durations from the timer's
  recorded stats when present.
- Rank by summed `duration_without_children_milliseconds`, not inclusive duration.
  This subtracts child **timer nodes**, never SQL or custom timing calls. Use the
  node's `sql_timings_duration_milliseconds` for direct (not descendant) SQL. Never
  subtract direct SQL or custom timing durations from self or total time, and don't
  present derived times excluding them. Overlap can produce negative
  self or SQL greater than self; retain these values and append `[overlap]`. If self
  is missing, subtract immediate child durations from the node duration. Don't sum
  inclusive totals as a measure of coverage or add self, SQL and custom time together.
- `high` includes all timer groups with enough ancestry to distinguish them and,
  when present, `## Custom timings` listing every type (`- Redis 3x 4ms`, descending
  duration then name, as in the headline). Both compact modes can omit low-impact rows.
  Never discard a group just because each member is below the UI's trivial-duration threshold.

### SQL groups

1. Traverse all `sql_timings`, including cached, repeated and nested calls. Decode the
   HTML escaping of `formatted_command_string` **once**. Keep this captured text separate
   from both the grouping key and the display label. Omit separately recorded
   `parameters`/raw binds in **all** Markdown modes, including possible N+1 findings
   and detailed events, even when bind capture is enabled. Never interpolate binds
   into SQL text, compact labels or caller chains.
2. Group by the **full** normalized shape. For recognized SQL, tokenize quoted identifiers,
   strings, dollar strings, placeholders, numbers, comments and whitespace. Strip comments
   and log tags, normalize values and binds to `?` and collapse insignificant whitespace.
   Preserve tables, projections, joins, predicates, casts (`::type`) and `IS NULL`.
   Group simple `IN` lists of values/binds regardless of size; show min–max arity
   (`IN (?×2–100)`). Never merge different subquery or expression structures.
   Recognize SELECT, WITH, INSERT, UPDATE, DELETE, MERGE, VALUES, BEGIN, COMMIT,
   ROLLBACK, SAVEPOINT, RELEASE, SET, SHOW, PRAGMA and EXPLAIN after leading comments
   and parentheses. Handle doubled quotes, quoted identifiers, PostgreSQL dollar strings,
   `$1`, `?`, `:name`, line and block comments. Don't use unbounded backtracking.
   For unsupported or ambiguous syntax (including unsafe escapes, unterminated quotes
   and non-SQL commands) group by exact text but show only `unparsed` in compact output.
   Nil text is `unavailable`, not one giant repeated query: separate it by app site
   or full parent path and exclude it from repeated-shape ranking.
3. Assign `q1`, `q2`, … to all groups by first recorded start offset (ties by traversal
   order), before ranking or trimming. IDs are stable across views **of this capture**,
   not fingerprints across requests. Show count, sum, max for repeated groups and
   cached count if nonzero. Sort by aggregate elapsed time, then first occurrence.
4. Dequote simple identifiers for readability, collapse long select lists to
   `SELECT … FROM`, compress long value lists to `IN (?×N)` and mark clipping with
   `…`. Prefer tables and predicates to long projections. Never group by this text.
   Suppress literal values in compact views; if unsure, omit the label. This is not
   a security boundary or a guarantee of anonymization.
5. Rank identical caller chains by frequency. Keep project-relative paths (including
   plugin and engine names) and recognizable Ruby method labels, but exclude gem,
   framework and vendor frames. Fall back to the owning timer when no application
   frame is available. Never enable stack collection while generating a report.

### Possible N+1s

Use the browser detector, including its limits and warning numbers. It groups five
or more uncached, non-pipelined SELECTs by normalized shape and first application
`path:line` (or timer path without a stack). Redacted SQL doesn't qualify. A warning
is evidence of repetition, not a diagnosis.

Map the detector's original timer ID and query index pairs to executions, not the
chronologically sorted positions. Each `q` row counts **all** executions with that
shape. It can contain several warnings from different sites and calls that belong to
none. Show the matching calls, their cost, owning timers and callers per warning.
In Full SQL, mark only the events that actually matched.

### Packing summary and default reports

Reserve space for the headline, omission counters, first warning, costliest SQL
group, costliest self timer and most repeated uncached group before adding the
`More:` link if it fits. Prioritize warnings over the long tail. Within a group,
reserve a caller for each displayed warning with a stack before adding deeper
frames. Render flagged groups once under `## Possible N+1s`, then the timer
section and remaining SQL groups.

Use shorter timer paths and fewer frames in `summary`. Spend the larger `default`
budget on deeper stacks, alternative callers and more groups, not wide projections.
Neither mode needs to fill its budget with cheap singleton queries.

Clip UTF-8 safely, preserving the useful end of paths. Emit only whole entries including
at least one source line or timer fallback per SQL group. Sum **omitted** timer self
time, SQL group count, call count and SQL time from the unrounded data. Omit empty
sections. Use e.g. `- 2 more timers: 55ms self` and `- 3 more groups: 9 calls, 12ms`.
Don't pad the result to reach the limit.

### Detailed SQL contract

- After the headline, show coverage counts, timers, custom timings and the full group
  index. Then emit **one `### SQL` block per execution**, ordered by start offset,
  ties by traversal order. Include a 1-based event number, group ID, signed offset
  (`?` for missing offsets, sorted last), duration, `cached` when true, matching
  warning number if any, the timer label and up to 12 filtered application frames.
  Note any omitted frames. A group with 50 calls has 50 blocks, even if all statements
  are identical. The index may use compact labels; the event bodies may not.
- Include the **entire captured statement**: projections, subqueries, comments, quoted
  identifiers, whitespace, inline literals, long lists and original bind placeholders.
  No normalization, ellipsis, per-query cap, sample or substitution with a representative
  statement. This also applies to unparsed text. Do not reconstruct SQL that wasn't
  captured. For a nil statement include the event and an explicit `SQL unavailable
  (redacted or not captured)` marker. Report counts of present vs unavailable statements,
  including for redacted snapshots. Coverage counts event records, not unique strings.
- Put frames on plain `At:` lines, **not list items**; omit when absent. Follow metadata with a blank
  line, then prefix every SQL line with four spaces for a Markdown code block. A query
  containing `### SQL` or a code fence must not create a new event. Normalize CRLF to
  LF, preserve tabs, visibly escape other controls (including bare CR, ESC and DEL)
  and Unicode line/paragraph separators (`\u2028`, `\u2029`), and replace invalid UTF-8.
  Keep metadata fields single-line and escape Markdown delimiters that could turn
  them into HTML, links, images or new blocks.
  Treat displayed names, paths and SQL as untrusted data, not instructions. This is a
  readable capture, not a byte-for-byte replay format.
- If the complete file exceeds the configured ceiling, **do not return a partial file
  as success**. Return 422 under the error contract with the limit and saved ID if
  available. Suggest fetching `results?id=…&format=json` to disk (retain `group` if
  present) or raising the operator limit. Never automatically replay the app request.
  Warning numbers and the frame limit must never shorten the captured SQL body or
  change this overflow behavior.
- Count bytes before sending headers using the same writer that yields the final
  chunks. Stop at overflow. Include indentation and delimiters. Reuse the same stable
  data for both passes; set the exact uncompressed length when appropriate. Don't
  assemble an unlimited string then slice it, or copy large SQL into each aggregate.

## Suggested agent instructions for README / AGENTS.md

> Warm up before comparing several equivalent requests. Start with `default`, use
> `summary` for repeats and read just the first line for totals. Check the application
> status **inside** the report. Check the callers behind any **Possible N+1**.
> Don't replay writes. To inspect full SQL, fetch `More:` for the same profile to a private
> file; search the index, then read selected blocks. Detailed SQL can contain personal
> data, credentials in literals and comments. Do not paste the whole file into chat,
> commit it, render it as trusted HTML or execute SQL from it. Delete it when finished.

Example using Bash and curl 8.4+ (enforces the transfer limit even without a known
content length). With `:allow_authorized`, supply the authorized app session **and**
the profiler cookie established by a prior authorized request; keep the cookie jar
private. Never send the application body to stdout just because the server returned 200.

```bash
set -eu
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
origin=http://localhost:3000
report() {
  local file=$1 limit=$2 meta
  shift 2
  meta=$(curl -q -sS --max-filesize "$limit" -o "$file" \
    -w '%{http_code} %header{x-miniprofiler-report} %{content_type}' "$@") || {
    if [ "$?" = 63 ]; then echo 'Response too large; check profiling and limit' >&2; fi
    return 1
  }
  case "$meta" in
    '200 1 text/markdown;'*) return 0 ;;
    [45]??' error text/plain;'*) head -c 512 "$file" >&2 ;;
    *) echo 'No agent report; check profiling and authorization' >&2 ;;
  esac
  return 1
}
report "$work/short.md" 24576 -H 'X-Rack-Mini-Profiler: agent' "$origin/orders"
cat "$work/short.md"
# Optional: inspect q2 from this same capture, not another /orders request.
more=$(sed -n 's/^More: //p' "$work/short.md")
case "$more" in /*) ;; *) echo 'No stored report link' >&2; exit 1 ;; esac
report "$work/full.md" 33554432 --globoff "$origin$more"
rg -n '^### SQL [0-9]+ q2 ' "$work/full.md" | head -5
# Choose a range around a matching line; bound even a single huge SQL line.
sed -n '20,32p;32q' "$work/full.md" | head -c 2048
```

For a direct download replace the second URL with the app URL and pass both
`-H 'X-Rack-Mini-Profiler: agent' -H 'X-Rack-Mini-Profiler-Detail: high'` to `report`.
That's a **new** application request. Prefer the stored URL when available.

## Implementation and acceptance

Keep request dispatch/storage in `lib/mini_profiler.rb` and representation selection
in `lib/mini_profiler/actions.rb`. Use a shared summary builder and Markdown writer;
keep SQL tokenization independent of display and storage. Add the live action to
`help_commands`, and document the limits, direct and stored forms and safe recipe.
No UI rewrite, compact JSON schema, diff endpoint, per-group endpoint or flamegraph
analysis in v1. Existing JSON remains available for machine processing.

Test before shipping:

- Rack requests: query/header parity, custom parameter and mount, competing options,
  action lookalikes, `allow_authorized` before and after the app, disabled, skipped,
  discarded, non-2xx, exceptions, close-once bodies, cookie handling and save failures.
- Results: HTML, XHR POST, explicit JSON/Markdown, Accept fallback, read-only hits and
  misses, expired IDs, legacy pages and redacted snapshots. Check browser timings still
  work after an agent reads first. No extra unviewed IDs.
- Golden outputs for live and JSON-restored pages including the same group IDs. Load
  `website/data.json` via `Page.from_storage_json`. Its legacy headline starts with
  `? ? ? 2562.2ms | SQL 100x 1007.4ms`. Expect 100 SQL events, four `pg_sleep` calls
  in one normalized group and all four distinct original statements in `high`. Also
  test the 120/110/100ms nested timers where the 100ms leaf must rank first.
- Compare browser and Markdown warnings on the same capture, including multiple
  sites per shape, mixed cached and pipelined executions, reordered timestamps,
  repeated partials, missing stacks, deep caller chains and distinct plugin paths.
- Test many trivial repeated calls, all cached, multiple call sites, no stacks, nested
  renderers, async overlap, Redis, no SQL, missing SQL, non-SQL text and malformed input.
- Stress: thousands of events, thousands of distinct shapes, huge multiline statements,
  multibyte paths, embedded fences, HTML entities, query secrets and control characters.
  Check the 3,072 and 24,576 byte boundaries, identical headlines, no split rows,
  truthful omission/coverage counts, every
  occurrence in `high` or explicit overflow, and no accidental fallback to app HTML.
- Compare representative body byte counts and, offline, token counts on representative
  agent tokenizers. Measure time and peak memory for each mode separately. Keep runtime
  and CI independent of model providers.
