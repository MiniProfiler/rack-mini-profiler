import { useImperativeHandle, useLayoutEffect, useRef, useState } from 'preact/hooks';
import { elideMiddle, formatDuration } from './format.js';
import { Queries } from './queries.jsx';
import { TimingDetails } from './timings.jsx';

function redisCount(page) {
  const redis = page.custom_timing_names?.find(name => name.toLowerCase() === 'redis');
  return redis ? page.custom_timing_stats?.[redis]?.count || 0 : 0;
}

function Warning({ repeated, duplicate }) {
  if (repeated) return <span class="profiler-nuclear profiler-alert" title="Possible N+1">!</span>;
  return duplicate && <span class="profiler-nuclear" title="Duplicate queries">!</span>;
}

function isEscape(event) {
  return event.key === 'Escape' || event.which === 27;
}

function Duration({ time }) {
  return (
    <span class="profiler-number profiler-duration-milliseconds">
      {formatDuration(time)} <span class="profiler-unit">ms</span>
    </span>
  );
}

function Counts({ sql, redis }) {
  return (
    <>
      <span class="profiler-number profiler-sql-count">{sql} <span class="profiler-unit">SQL</span></span>
      {redis != null && (
        <span class="profiler-number profiler-redis-count">{redis} <span class="profiler-unit">Redis</span></span>
      )}
    </>
  );
}

function Badge({ page, active, onClick, compact, showCounts, showRedis }) {
  const name = page.name || '';
  const sql = page.sql_count || 0;
  const redis = redisCount(page);
  const repeated = page.n_plus_one?.length > 0;
  const title = (showCounts ? `${name} · ${sql} SQL${redis ? ` · ${redis} Redis` : ''}` : name) +
    (repeated ? ' · Possible N+1' : '');
  const variant = compact ? 'profiler-totals' : 'profiler-request';
  const label = compact && title ? `${formatDuration(page.duration_milliseconds)} ms, ${title}` : undefined;
  return (
    <button type="button" aria-expanded={active} aria-label={label} onClick={onClick} title={title}
      class={`profiler-button ${variant}${active ? ' profiler-button-active' : ''}`}>
      <Warning repeated={repeated} duplicate={page.has_duplicate_sql_timings} />
      <Duration time={page.duration_milliseconds} />
      {!compact && <span class="profiler-name">{elideMiddle(name)}</span>}
      {!compact && showCounts && <Counts sql={sql} redis={showRedis ? redis : null} />}
    </button>
  );
}

const viewportMargin = 4;
const arrowSize = 10;

// The popup is positioned against the fixed container rather than inside the
// scrolling list, so line it up with its row by hand and keep it on screen.
function usePlacement(popup, arrow) {
  useLayoutEffect(() => {
    const element = popup.current;
    const results = element.closest('.profiler-results');
    const row = element.parentElement.querySelector('.profiler-button');
    if (!results || !row) return;
    const list = results.querySelector('.profiler-list');

    function place() {
      element.style.top = element.style.bottom = '';
      arrow.current.style.display = 'none';
      // Narrow viewports pin the popup to the screen edges instead.
      if (getComputedStyle(element).position === 'fixed') return;
      const box = results.getBoundingClientRect();
      const target = row.getBoundingClientRect();
      const rowTop = target.top - box.top;
      const height = element.offsetHeight;
      // Keep clear of space the host reserves at the top, e.g. a fixed header.
      const minTop = (parseFloat(getComputedStyle(element).scrollMarginTop) || 0) + viewportMargin;
      const top = Math.max(minTop - box.top,
        Math.min(rowTop, window.innerHeight - box.top - height - viewportMargin));
      element.style.top = `${top}px`;
      element.style.bottom = 'auto';
      const arrowTop = rowTop + (target.height - arrowSize) / 2;
      if (arrowTop >= top + viewportMargin && arrowTop + arrowSize <= top + height - viewportMargin) {
        arrow.current.style.top = `${arrowTop}px`;
        arrow.current.style.display = '';
      }
    }

    place();
    const observer = typeof ResizeObserver === 'function' ? new ResizeObserver(place) : null;
    observer?.observe(element);
    list?.addEventListener('scroll', place, { passive: true });
    window.addEventListener('resize', place);
    return () => {
      observer?.disconnect();
      list?.removeEventListener('scroll', place);
      window.removeEventListener('resize', place);
    };
  }, [popup, arrow]);
}

function Popup({ page, options, selection, onShowQueries, onCloseQueries, onClose }) {
  const popup = useRef(null);
  const arrow = useRef(null);
  usePlacement(popup, arrow);
  return (
    <>
      <div class="profiler-popup" ref={popup} role="dialog" aria-label={`Profile for ${page.name || 'request'}`}>
        <TimingDetails page={page} options={options} onShowQueries={onShowQueries} onClose={onClose} />
      </div>
      <span class="profiler-popup-arrow" ref={arrow} aria-hidden="true" />
      {page.has_sql_timings && selection && (
        <Queries page={page} selection={selection} settingsPath={options.path} onClose={onCloseQueries} />
      )}
    </>
  );
}

export function FullResult({ page, options }) {
  const [selection, setSelection] = useState(null);
  return (
    <div class="profiler-result">
      <div class="profiler-popup">
        <TimingDetails page={page} options={options} onShowQueries={target => setSelection(target)} />
      </div>
      {page.has_sql_timings && (
        <Queries page={page} full selection={selection} settingsPath={options.snapshotGroup ? null : options.path} />
      )}
    </div>
  );
}

function Totals({ count, time, sql, redis, hasDuplicates, repeated, expanded, onClick }) {
  const title = `${count} requests${sql != null ? ` · ${sql} SQL` : ''}${redis ? ` · ${redis} Redis` : ''}` +
    (repeated ? ' · Possible N+1' : '');
  return (
    <div class="profiler-result">
      <button type="button" class="profiler-button profiler-totals profiler-stack-toggle" aria-expanded={expanded}
        title={title} aria-label={`${formatDuration(time)} ms total, ${title}`} onClick={onClick}>
        <Warning repeated={repeated} duplicate={hasDuplicates} />
        <Duration time={time} />
        <span class="profiler-reqs">×{count}</span>
        <span class="profiler-chevron" aria-hidden="true" />
        {expanded && sql != null && <Counts sql={sql} redis={redis} />}
      </button>
    </div>
  );
}

// Keep the page load listed; later requests share the rest of the limit.
function retain(results, limit, pinnedId) {
  if (results.length <= limit) return results;
  if (!pinnedId || !results.some(result => result.id === pinnedId)) return results.slice(-limit);
  const others = results.filter(result => result.id !== pinnedId);
  const kept = new Set(limit > 1 ? others.slice(1 - limit) : []);
  return results.filter(result => result.id === pinnedId || kept.has(result));
}

const empty = { results: [], count: 0, time: 0, sql: 0, redis: 0, expanded: false, active: null, selection: null };

export function Profiler({ ref, container, options }) {
  const [{ results, count, time, sql, redis, expanded, active, selection }, setState] = useState(empty);
  const checkEvictedFocus = useRef(false);
  const focusActive = useRef(false);

  const compact = options.collapseResults && !options.showControls;
  const stack = compact && count > 1;
  const showRedis = options.showTotalSqlCount && redis > 0;
  const bottom = options.renderVerticalPosition === 'bottom';
  const open = active !== null || (stack && expanded);

  function clear() {
    checkEvictedFocus.current = false;
    setState(empty);
  }

  useImperativeHandle(ref, () => ({
    clear,
    // Aggregate every request, but only retain details for the last N traces.
    add(page, id) {
      if (!(options.maxTracesToShow > 0)) return;
      if (container.contains(document.activeElement)) checkEvictedFocus.current = true;
      setState(previous => {
        const nextResults = retain([...previous.results, { page, id }], options.maxTracesToShow, options.currentId);
        const keepActive = previous.active !== null && nextResults.some(result => result.id === previous.active);
        return {
          ...previous,
          results: nextResults,
          count: previous.count + 1,
          time: previous.time + (page.duration_milliseconds || 0),
          sql: previous.sql + (page.sql_count || 0),
          redis: previous.redis + redisCount(page),
          active: keepActive ? previous.active : null,
          selection: keepActive ? previous.selection : null,
        };
      });
    },
  }), [options, container]);

  function select(id) {
    // Keep a single open request visible when a second response arrives.
    setState(previous => ({ ...previous, active: id, selection: null, expanded: compact }));
  }

  function closeDetails() {
    if (container.contains(document.activeElement)) container.querySelector('.profiler-button-active')?.focus();
    setState(previous => ({ ...previous, active: null, selection: null, expanded: compact && previous.count > 1 }));
  }

  function collapse() {
    if (container.contains(document.activeElement)) container.querySelector('.profiler-totals')?.focus();
    setState(previous => ({ ...previous, expanded: false, active: null, selection: null }));
  }

  function openQueries(target, trigger) {
    setState(previous => ({ ...previous, selection: { ...target, trigger } }));
  }

  function closeQueries() {
    if (container.contains(document.activeElement)) selection?.trigger?.focus();
    setState(previous => ({ ...previous, selection: null }));
  }

  function toggleMinimize() {
    if (container.classList.toggle('profiler-min')) collapse();
  }

  useLayoutEffect(() => {
    if (selection && container.contains(document.activeElement)) {
      container.querySelector('.profiler-queries .profiler-close')?.focus({ preventScroll: true });
    }
  }, [selection, container]);

  useLayoutEffect(() => {
    if (!checkEvictedFocus.current) return;
    checkEvictedFocus.current = false;
    if (document.activeElement === document.body && container.style.display !== 'none') {
      (container.querySelector('.profiler-totals') || container.querySelector('.profiler-button'))?.focus();
    }
  }, [results, container]);

  useLayoutEffect(() => {
    if (!focusActive.current) return;
    focusActive.current = false;
    container.querySelector('.profiler-button-active')?.focus();
  }, [active, container]);

  // Arrow keys step through requests while one is open, unless the host page
  // or a dialog control is using them.
  useLayoutEffect(() => {
    if (active === null || selection) return;
    function move(event) {
      const step = { ArrowDown: 1, ArrowUp: -1 }[event.key];
      if (!step || event.altKey || event.ctrlKey || event.metaKey || event.shiftKey) return;
      if (container.style.display === 'none') return;
      const { target } = event;
      const page = [document, document.body, document.documentElement].includes(target);
      if (!page && !container.contains(target)) return;
      if (target.closest?.('input, select, textarea, [contenteditable], dialog')) return;
      event.preventDefault();
      const next = results[results.findIndex(result => result.id === active) + step];
      if (!next) return;
      focusActive.current = container.contains(document.activeElement);
      select(next.id);
    }
    document.addEventListener('keydown', move);
    return () => document.removeEventListener('keydown', move);
  }, [active, selection, results, container]);

  useLayoutEffect(() => {
    if (!open) return;
    function dismiss(event) {
      if (container.style.display === 'none') return;
      if (event.type === 'keyup') {
        if (!isEscape(event)) return;
        if (selection) closeQueries();
        else if (active !== null) closeDetails();
        else collapse();
      } else if (!event.composedPath().includes(container)) {
        collapse();
      }
    }
    document.addEventListener('click', dismiss);
    document.addEventListener('keyup', dismiss);
    return () => {
      document.removeEventListener('click', dismiss);
      document.removeEventListener('keyup', dismiss);
    };
  }, [open, selection, active, container]);

  const totals = stack && (
    <Totals count={count} time={time} sql={options.showTotalSqlCount ? sql : null}
      redis={showRedis ? redis : null} expanded={expanded}
      repeated={results.some(({ page }) => page.n_plus_one?.length > 0)}
      hasDuplicates={results.some(({ page }) => page.has_duplicate_sql_timings)}
      onClick={() => expanded ? collapse() : setState(previous => ({ ...previous, expanded: true }))} />
  );
  return (
    <>
      {!bottom && totals}
      {(!stack || expanded) && (
        <div class="profiler-list">
          {results.map(({ page, id }) => (
            <div class="profiler-result" key={id}>
              <Badge page={page} compact={compact && count === 1} active={active === id}
                showCounts={options.showTotalSqlCount} showRedis={showRedis}
                onClick={() => active === id ? closeDetails() : select(id)} />
              {active === id && (
                <Popup page={page} options={options} selection={selection}
                  onShowQueries={openQueries} onCloseQueries={closeQueries} onClose={closeDetails} />
              )}
            </div>
          ))}
        </div>
      )}
      {bottom && totals}
      {options.showControls && (
        <div class="profiler-controls">
          <button type="button" class="profiler-min-max" title="Minimize or restore" onClick={toggleMinimize}>m</button>
          <button type="button" class="profiler-clear" title="Clear results" onClick={clear}>c</button>
        </div>
      )}
    </>
  );
}
