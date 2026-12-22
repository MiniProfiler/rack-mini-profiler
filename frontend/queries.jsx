import { Fragment, options } from 'preact';
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'preact/hooks';
import { AgentReport } from './agent-report.jsx';
import { formatDuration } from './format.js';
import { copyIcon, doneIcon } from './icons.jsx';
import { fetchSettings } from './settings.js';
import { decodeCommand, formatParameters, getSqlTimings, renderExecuteType } from './sql.js';

const keywords = new Set(`
  select distinct from where and or not in is null like between exists as join inner left
  right outer on group by having order asc desc limit offset union all with case when then
  else end insert into values update set delete returning begin commit rollback count sum max min avg
`.trim().split(/\s+/));

// Match comments and quoted text before looking for numbers and keywords.
const tokens = /--[^\r\n]*|\/\*[\s\S]*?(?:\*\/|$)|'(?:''|[^'])*'|"(?:""|[^"])*"|`[^`]*`|\b\d+(?:\.\d+)?\b|\b\w+\b/g;

// `compact` renders an icon and a bare label for the per-query hover toolbar.
export function CopyButton({ label, target, text, reveal, compact = false }) {
  const [status, setStatus] = useState('');
  useEffect(() => {
    if (!status) return;
    const timer = setTimeout(() => setStatus(''), 2000);
    return () => clearTimeout(timer);
  }, [status]);

  async function copy() {
    try {
      await navigator.clipboard.writeText(text);
      setStatus('Copied');
    } catch {
      if (!target.current?.isConnected) return;
      reveal?.();
      setStatus('Selecting');
    }
  }

  // Wait for any folded frames to render before selecting. Leave the full
  // text selected for manual copying if the browser also blocks execCommand.
  useLayoutEffect(() => {
    if (status !== 'Selecting') return;
    const selection = window.getSelection();
    selection.selectAllChildren(target.current);
    setStatus('Selected');
    try {
      if (document.execCommand?.('copy')) {
        selection.removeAllRanges();
        setStatus('Copied');
      }
    } catch {
      // The selection is still available for Ctrl/Cmd+C.
    }
  }, [status]);

  if (!compact) {
    return (
      <button type="button" class="profiler-action profiler-copy" aria-live="polite" onClick={copy}>
        {status || `Copy ${label}`}
      </button>
    );
  }
  return (
    <button type="button" class="profiler-action profiler-copy" aria-live="polite" title={`Copy ${label}`}
      data-status={status || undefined} onClick={copy}>
      {status === 'Copied' ? doneIcon : copyIcon}
      {status || <><span class="profiler-visually-hidden">Copy </span>{label}</>}
    </button>
  );
}

// Long step names are usually paths; prefer wrapping them at a separator.
function breakAfterSlashes(name) {
  if (!name?.includes('/')) return name;
  return name.split('/').flatMap((part, i) => (i ? ['/', <wbr />, part] : [part]));
}

const INITIAL_ROWS = 60;
const CHUNK_ROWS = 100;
const HIGHLIGHT_LIMIT = 60;

function highlightedSql(sql) {
  const parts = [];
  let start = 0;
  for (const match of sql.matchAll(tokens)) {
    const token = match[0];
    let kind;
    if (keywords.has(token.toLowerCase())) kind = 'kwd';
    else if (/^['"`]/.test(token)) kind = 'str';
    else if (/^[-/]/.test(token)) kind = 'com';
    else if (/^\d/.test(token)) kind = 'lit';
    else continue;
    if (match.index > start) parts.push(sql.slice(start, match.index));
    parts.push(<span class={kind}>{token}</span>);
    start = match.index + token.length;
  }
  if (start < sql.length) parts.push(sql.slice(start));
  return parts;
}

function matchesSelection(query, selection) {
  if (selection.queryKeys) return selection.queryKeys.has(query.query_key);
  if (selection.timingIds) return selection.timingIds.has(String(query.parent_timing_id));
  return false;
}

function matchesRow(row, selection) {
  const key = row.dataset?.queryKey;
  if (!key) return false;
  if (selection.queryKeys) return selection.queryKeys.has(key);
  if (selection.timingIds) return selection.timingIds.has(row.dataset.timingId);
  return true;
}

// Preact batches hook updates onto a microtask by default; temporarily
// capturing debounceRendering commits the update synchronously for beforeprint.
function flushSync(callback) {
  const prevDebounce = options.debounceRendering;
  let flush;
  options.debounceRendering = cb => { flush = cb; };
  try {
    callback();
    flush?.();
  } finally {
    options.debounceRendering = prevDebounce;
  }
}

function chunkCountForIndex(index) {
  if (index < INITIAL_ROWS) return 1;
  return 1 + Math.ceil((index + 1 - INITIAL_ROWS) / CHUNK_ROWS);
}

// Share one observer across large query lists so only visible rows build
// syntax-highlight spans while offscreen rows stay lightweight plain text.
function useHighlightObserver(container, full, active) {
  const observerRef = useRef(null);
  const callbacksRef = useRef(new Map());

  useEffect(() => {
    if (!active || typeof IntersectionObserver !== 'function') return;
    const callbacks = callbacksRef.current;
    const observer = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (!entry.isIntersecting) continue;
        observer.unobserve(entry.target);
        const reveal = callbacks.get(entry.target);
        if (reveal) {
          callbacks.delete(entry.target);
          reveal();
        }
      }
    }, { root: full ? null : container.current, rootMargin: '200px 0px' });
    observerRef.current = observer;
    for (const el of callbacks.keys()) observer.observe(el);
    return () => {
      observer.disconnect();
      observerRef.current = null;
    };
  }, [container, full, active]);

  return useMemo(() => {
    if (!active || typeof IntersectionObserver !== 'function') return null;
    return (el, reveal) => {
      const callbacks = callbacksRef.current;
      callbacks.set(el, reveal);
      observerRef.current?.observe(el);
      return () => {
        callbacks.delete(el);
        observerRef.current?.unobserve(el);
      };
    };
  }, [active]);
}

// Number each N+1 finding's queries in list order. Members of different
// findings can interleave, so every row carries its own tag.
// Count only the rows actually shown so a malformed recording (a missing
// query or a duplicated timer ID) can't produce "6 / 5" or repeated positions.
function nPlusOneFindings(page, queries) {
  const findings = page.n_plus_one ?? [];
  const byKey = new Map();
  findings.forEach(({ queries: members }, index) => {
    const finding = { number: findings.length > 1 ? index + 1 : null, count: 0 };
    for (const [id, position] of members) {
      const key = `${id}:${position}`;
      if (!byKey.has(key)) byKey.set(key, finding);
    }
  });
  const rows = new Map();
  for (const query of queries) {
    const finding = byKey.get(query.query_key);
    if (finding) rows.set(query, { finding, position: ++finding.count });
  }
  return rows;
}

function NPlusOneTag({ finding: { finding: { number, count }, position } }) {
  const name = `N+1${number ? ` #${number}` : ''}`;
  const description = `Possible ${name}, query ${position} of ${count}`;
  return (
    <div class="profiler-n-plus-one-tag" title={description}>
      <span class="profiler-visually-hidden">{description}</span>
      <span aria-hidden="true"><span class="profiler-n-plus-one-name">{name}</span> {position} / {count}</span>
    </div>
  );
}

function QueryRow({ query, finding, deferHighlight, observeHighlight }) {
  const command = useMemo(
    () => query.formatted_command_string && decodeCommand(query.formatted_command_string),
    [query.formatted_command_string],
  );
  const [revealed, setRevealed] = useState(false);
  const shouldHighlight = !deferHighlight || revealed;
  const highlighted = useMemo(
    () => (command && shouldHighlight ? highlightedSql(command) : command),
    [command, shouldHighlight],
  );
  const sql = useRef(null);
  const trace = useRef(null);
  const [expanded, setExpanded] = useState(false);

  useEffect(() => {
    if (shouldHighlight || !command || !observeHighlight || !sql.current) return;
    return observeHighlight(sql.current.closest('pre') || sql.current, () => setRevealed(true));
  }, [shouldHighlight, command, observeHighlight]);
  const { stack_trace_snippet: backtrace, traceFold: fold } = query;
  const firstFetch = query.execute_type === 3
    ? `first result fetched: ${query.first_fetch_duration_milliseconds}ms`
    : undefined;
  return (
    <tr class={[query.row_class, finding && 'profiler-n-plus-one-query'].filter(Boolean).join(' ') || undefined}
      data-timing-id={query.parent_timing_id} data-query-key={query.query_key}>
      <td class="profiler-info">
        {finding && <NPlusOneTag finding={finding} />}
        <div>{breakAfterSlashes(query.parent_timing_name)}</div>
        <div class="profiler-number">
          <span class="profiler-unit">T+</span>{formatDuration(query.start_milliseconds)} <span class="profiler-unit">ms</span>
        </div>
        <div>
          {query.is_duplicate && <span class="profiler-warning">DUPLICATE </span>}
          {renderExecuteType(query.execute_type)}
        </div>
        <div title={firstFetch}>
          {formatDuration(query.duration_milliseconds)} <span class="profiler-unit">ms</span>
        </div>
        {query.row_count > 0 && (
          <div title="number and type of records instantiated by query">
            {query.class_name}: {query.row_count}
          </div>
        )}
      </td>
      <td>
        <div class="query">
          {(command || backtrace) && (
            <div class="profiler-copy-actions">
              {command && <CopyButton compact label="SQL" target={sql} text={command} />}
              {backtrace && (
                <CopyButton compact label="Backtrace" target={trace} text={backtrace} reveal={() => setExpanded(true)} />
              )}
            </div>
          )}
          {query.cached && <span class="cached"> [CACHE] </span>}
          {command ? (
            <pre class="prettyprint lang-sql">
              <code><span ref={sql}>{highlighted}</span>; {formatParameters(query.parameters)}</code>
            </pre>
          ) : <i>Query redacted</i>}
          {backtrace && (
            <pre class="profiler-stack-trace" ref={trace}>{fold && !expanded ? fold.prefix : backtrace}</pre>
          )}
          {fold && (
            <button type="button" class="profiler-action profiler-toggle-frames" aria-expanded={expanded}
              title="Frames shared with the previous query" onClick={() => setExpanded(!expanded)}>
              {expanded ? 'Hide' : 'Show'} {fold.count} shared frames
            </button>
          )}
        </div>
      </td>
    </tr>
  );
}

function Gap({ gap }) {
  const trivial = gap.duration < 4;
  return (
    <tr class={trivial ? 'profiler-gap-info profiler-trivial-gaps' : 'profiler-gap-info'}>
      <td class="profiler-info">{gap.duration} <span class="profiler-unit">ms</span></td>
      <td class="query">
        <div>{gap.topReason.name} — {gap.topReason.duration.toFixed(2)} <span class="profiler-unit">ms</span></div>
      </td>
    </tr>
  );
}

function QueryChunk({ queries, findings, start, end, deferHighlight, observeHighlight }) {
  const rows = [];
  for (let i = start; i < end; i++) {
    const query = queries[i];
    rows.push(
      <Fragment key={query.query_key}>
        <Gap gap={query.prevGap} />
        <QueryRow query={query} finding={findings.get(query)}
          deferHighlight={deferHighlight} observeHighlight={observeHighlight} />
        {query.nextGap && <Gap gap={query.nextGap} />}
      </Fragment>
    );
  }
  return rows;
}

// Traces can also be missing because of the duration threshold or the app's
// filters, so only offer to turn them on once we know the setting is off.
function BacktraceSetting({ path }) {
  const [enabled, setEnabled] = useState(null);
  const [busy, setBusy] = useState(false);
  const [failed, setFailed] = useState(false);

  useEffect(() => {
    const controller = new AbortController();
    fetchSettings(path, controller.signal).then(settings => {
      if (!controller.signal.aborted && settings.enabled && settings.backtrace === 'none') setEnabled(false);
    }).catch(() => {});
    return () => controller.abort();
  }, [path]);

  // Closing the queries doesn't abort a save the user asked for.
  async function toggle() {
    if (busy) return;
    setBusy(true);
    try {
      const settings = await fetchSettings(path, undefined, { backtrace: enabled ? 'none' : 'normal' });
      setEnabled(settings.backtrace !== 'none');
      setFailed(false);
    } catch {
      setFailed(true);
    } finally {
      setBusy(false);
    }
  }

  if (enabled === null) return null;
  const message = failed ? `Could not turn ${enabled ? 'off' : 'on'} backtraces`
    : enabled ? 'Backtraces on for new requests' : 'Backtraces off';
  return (
    <span class="profiler-backtrace-setting">
      <span role="status" data-failed={failed || undefined}>{message}</span>
      {' · '}
      <button type="button" class="profiler-action" aria-disabled={busy} onClick={toggle}>
        {failed ? 'Retry' : enabled ? 'Undo' : 'Turn on'}
      </button>
    </span>
  );
}

export function Queries({ page, options, full, selection, onClose }) {
  // Session settings don't affect how snapshots are recorded.
  const settingsPath = options.snapshotGroup ? null : options.path;
  const container = useRef(null);
  const tbody = useRef(null);
  const highlightState = useRef({ selection: null, queries: null, scrolled: false, scannedRows: 0, highlighted: [] });
  const queries = useMemo(() => getSqlTimings(page.root), [page.root]);
  const findings = useMemo(() => nPlusOneFindings(page, queries), [page.n_plus_one, queries]);
  const hasBacktraces = useMemo(() => queries.some(query => query.stack_trace_snippet), [queries]);
  const [showTrivial, setShowTrivial] = useState(false);
  const deferHighlight = queries.length > HIGHLIGHT_LIMIT;
  const observeHighlight = useHighlightObserver(container, full, deferHighlight);

  // Cache chunk VNodes so appending later chunks or toggling trivial gaps
  // lets Preact skip diffing already-mounted rows.
  const chunks = useMemo(() => {
    const list = [];
    for (let start = 0; start < queries.length; ) {
      const end = Math.min(queries.length, start + (start === 0 ? INITIAL_ROWS : CHUNK_ROWS));
      list.push(
        <QueryChunk key={start} queries={queries} findings={findings} start={start} end={end}
          deferHighlight={deferHighlight} observeHighlight={observeHighlight} />
      );
      start = end;
    }
    return list;
  }, [queries, findings, deferHighlight, observeHighlight]);

  const [progress, setProgress] = useState(() => ({
    queries,
    chunks: window.matchMedia?.('print')?.matches ? chunks.length : 1,
  }));
  const visibleChunks = progress.queries === queries ? progress.chunks : 1;

  const requiredChunks = useMemo(() => {
    if (!selection || (!selection.queryKeys && !selection.timingIds)) return 1;
    const first = queries.findIndex(query => matchesSelection(query, selection));
    return first === -1 ? 1 : chunkCountForIndex(first);
  }, [queries, selection]);

  const highWater = useRef({ queries, chunks: 1 });
  if (highWater.current.queries !== queries) highWater.current = { queries, chunks: 1 };
  const renderedChunks = Math.min(
    chunks.length,
    Math.max(visibleChunks, requiredChunks, highWater.current.chunks),
  );
  highWater.current.chunks = renderedChunks;

  useEffect(() => {
    if (renderedChunks >= chunks.length) return;
    const schedule = typeof requestAnimationFrame === 'function'
      ? requestAnimationFrame
      : callback => setTimeout(callback, 0);
    const cancel = typeof requestAnimationFrame === 'function'
      ? cancelAnimationFrame
      : clearTimeout;
    const id = schedule(() => {
      setProgress(previous => {
        const current = previous.queries === queries ? previous.chunks : 1;
        return { queries, chunks: Math.min(chunks.length, Math.max(current, renderedChunks) + 1) };
      });
    });
    return () => cancel(id);
  }, [queries, renderedChunks, chunks.length]);

  useLayoutEffect(() => {
    if (renderedChunks >= chunks.length) return;
    const renderAll = () => flushSync(() => setProgress({ queries, chunks: chunks.length }));
    window.addEventListener('beforeprint', renderAll);
    return () => window.removeEventListener('beforeprint', renderAll);
  }, [queries, renderedChunks, chunks.length]);

  useLayoutEffect(() => {
    const panel = container.current;
    const body = tbody.current;
    if (!selection || !panel || !body) return;
    const state = highlightState.current;
    const isNewSelection = state.selection !== selection || state.queries !== queries;
    const hasHighlight = Boolean(selection.timingIds || selection.queryKeys);
    if (!isNewSelection && !hasHighlight && state.scrolled) return;

    const rows = body.children;
    const start = isNewSelection ? 0 : state.scannedRows;
    const matched = [];
    for (let i = start; i < rows.length; i++) {
      const row = rows[i];
      if (!matchesRow(row, selection)) continue;
      matched.push(row);
      if (!hasHighlight) break;
    }

    state.selection = selection;
    state.queries = queries;
    state.scannedRows = rows.length;
    if (isNewSelection) state.scrolled = false;
    if (!matched.length) return;

    if (!state.scrolled) {
      state.scrolled = true;
      // Reading layout after cleanup also restarts the animation on repeated clicks.
      const top = matched[0].getBoundingClientRect().top - 100;
      if (full) window.scrollBy(0, top);
      else panel.scrollTop += top - panel.getBoundingClientRect().top;
    }

    if (hasHighlight) {
      for (const row of matched) {
        row.classList.add('profiler-query-highlight');
        state.highlighted.push(row);
      }
    }
  }, [selection, full, queries, renderedChunks]);

  useLayoutEffect(() => {
    return () => {
      for (const row of highlightState.current.highlighted) {
        row.classList.remove('profiler-query-highlight');
      }
      highlightState.current = { selection: null, queries: null, scrolled: false, scannedRows: 0, highlighted: [] };
    };
  }, [selection, queries]);

  return (
    <>
      {!full && <div class="profiler-queries-bg" onClick={onClose} />}
      <div class="profiler-queries" data-show-trivial={showTrivial} ref={container}>
        <table>
          <thead>
            <tr>
              <th class="ta-right" title="Step, start time, query type, duration and records">Step &amp; timing</th>
              <th class="ta-left">
                <div class="profiler-queries-header">
                  <div>
                    <span>
                      {hasBacktraces ? 'SQL & backtrace' : 'SQL'}
                      {!hasBacktraces && queries.length > 0 && settingsPath && <BacktraceSetting path={settingsPath} />}
                    </span>
                    {page.id && <AgentReport id={page.id} options={options} />}
                  </div>
                  {!full && (
                    <button type="button" class="profiler-action profiler-close" aria-label="Close SQL queries"
                      title="Close" onClick={onClose}>×</button>
                  )}
                </div>
              </th>
            </tr>
          </thead>
          <tbody ref={tbody}>{chunks.slice(0, renderedChunks)}</tbody>
        </table>
        <p class="profiler-trivial-gap-container">
          <button type="button" class="profiler-action profiler-toggle-trivial-gaps" aria-pressed={showTrivial}
            onClick={() => setShowTrivial(!showTrivial)}>
            {showTrivial ? 'hide' : 'show'} trivial gaps
          </button>
        </p>
      </div>
    </>
  );
}
