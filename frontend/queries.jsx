import { Fragment } from 'preact';
import { useEffect, useLayoutEffect, useMemo, useRef, useState } from 'preact/hooks';
import { formatDuration } from './format.js';
import { decodeCommand, formatParameters, getSqlTimings, renderExecuteType } from './sql.js';

const keywords = new Set(`
  select distinct from where and or not in is null like between exists as join inner left
  right outer on group by having order asc desc limit offset union all with case when then
  else end insert into values update set delete returning begin commit rollback count sum max min avg
`.trim().split(/\s+/));

// Match comments and quoted text before looking for numbers and keywords.
const tokens = /--[^\r\n]*|\/\*[\s\S]*?(?:\*\/|$)|'(?:''|[^'])*'|"(?:""|[^"])*"|`[^`]*`|\b\d+(?:\.\d+)?\b|\b\w+\b/g;

export function CopyButton({ label, target, text, reveal }) {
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

  return (
    <button type="button" class="profiler-action profiler-copy" aria-live="polite" onClick={copy}>
      {status || `Copy ${label}`}
    </button>
  );
}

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
    parts.push(sql.slice(start, match.index), <span class={kind}>{token}</span>);
    start = match.index + token.length;
  }
  parts.push(sql.slice(start));
  return parts;
}

function QueryRow({ query }) {
  const { command, highlighted } = useMemo(() => {
    const decoded = query.formatted_command_string && decodeCommand(query.formatted_command_string);
    return { command: decoded, highlighted: decoded ? highlightedSql(decoded) : null };
  }, [query.formatted_command_string]);
  const sql = useRef(null);
  const trace = useRef(null);
  const [expanded, setExpanded] = useState(false);
  const { stack_trace_snippet: backtrace, traceFold: fold } = query;
  const firstFetch = query.execute_type === 3
    ? `first result fetched: ${query.first_fetch_duration_milliseconds}ms`
    : undefined;
  return (
    <tr class={query.row_class} data-timing-id={query.parent_timing_id} data-query-key={query.query_key}>
      <td class="profiler-info">
        <div>{query.parent_timing_name}</div>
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
          <div class="profiler-copy-actions">
            {command && <CopyButton label="SQL" target={sql} text={command} />}
            {backtrace && (
              <CopyButton label="backtrace" target={trace} text={backtrace} reveal={() => setExpanded(true)} />
            )}
          </div>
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

export function Queries({ page, full, selection, onClose }) {
  const container = useRef(null);
  const queries = useMemo(() => getSqlTimings(page.root), [page.root]);
  const [showTrivial, setShowTrivial] = useState(false);
  const rows = useMemo(() => queries.map(query => (
    <Fragment key={query.query_key}>
      <Gap gap={query.prevGap} />
      <QueryRow query={query} />
      {query.nextGap && <Gap gap={query.nextGap} />}
    </Fragment>
  )), [queries]);

  useLayoutEffect(() => {
    if (!selection) return;
    const panel = container.current;
    const rows = Array.from(panel.querySelectorAll('tr[data-query-key]')).filter(row => {
      if (selection.queryKeys) return selection.queryKeys.has(row.dataset.queryKey);
      if (selection.timingIds) return selection.timingIds.has(row.dataset.timingId);
      return true;
    });
    if (!rows.length) return;

    // Reading layout after cleanup also restarts the animation on repeated clicks.
    const top = rows[0].getBoundingClientRect().top - 100;
    if (full) window.scrollBy(0, top);
    else panel.scrollTop += top - panel.getBoundingClientRect().top;

    if (!selection.timingIds && !selection.queryKeys) return;
    rows.forEach(row => row.classList.add('profiler-query-highlight'));
    return () => rows.forEach(row => row.classList.remove('profiler-query-highlight'));
  }, [selection, full, queries]);

  return (
    <>
      {!full && <div class="profiler-queries-bg" onClick={onClose} />}
      <div class="profiler-queries" data-show-trivial={showTrivial} ref={container}>
        <table>
          <thead>
            <tr>
              <th class="ta-right" title="Step, start time, query type, duration and records">Step &amp; timing</th>
              <th class="ta-left">
                SQL &amp; backtrace
                {!full && (
                  <button type="button" class="profiler-action profiler-close" aria-label="Close SQL queries"
                    title="Close" onClick={onClose}>×</button>
                )}
              </th>
            </tr>
          </thead>
          <tbody>{rows}</tbody>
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
