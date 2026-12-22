import { useMemo, useRef, useState } from 'preact/hooks';
import { timingRows } from './timing-rows.js';
import { clientTimeline, getClientTimings } from './client-timeline.js';
import { ClientTimings } from './client-timings.jsx';
import { formatDuration, formatOffset, formatPercentage, renderDate } from './format.js';
import { More } from './more.jsx';

function timingLabel(name) {
  return name.toLowerCase() === 'redis' ? 'Redis' : name;
}

// Share, snapshots and flamegraph history live in the more dialog.
function ActionLinks({ page, options }) {
  const { path } = options;
  const id = encodeURIComponent(page.id);
  return (
    <span class="profiler-actions-end">
      {page.has_flamegraph && (
        <a href={`${path}flamegraph?id=${id}`} class="profiler-show-flamegraph" target="_blank" rel="noopener noreferrer">flamegraph</a>
      )}
      {page.has_memory_report && (
        <a href={`${path}memory?id=${id}`} class="profiler-show-memory" target="_blank" rel="noopener noreferrer">memory</a>
      )}
      <More page={page} options={options} />
    </span>
  );
}

// Each service gets one cell: a count, then the time spent in this step.
function SqlCell({ timing, onShowQueries, flagged }) {
  const count = timing.sqlCount ?? timing.sql_timings?.length;
  if (!count) return <td />;
  function showQueries(event) {
    const timingIds = new Set((timing.members ?? [timing]).map(step => String(step.id)));
    onShowQueries({ timingIds }, event.currentTarget);
  }
  const duplicate = timing.has_duplicate_sql_timings;
  const repeated = timing.members ? timing.members.some(step => flagged.has(step.id)) : flagged.has(timing.id);
  const warning = repeated ? 'Possible N+1' : duplicate ? 'Duplicate queries' : '';
  const titles = [warning, `${count} SQL in ${formatDuration(timing.sql_timings_duration_milliseconds)} ms, excluding children`];
  const { executed_readers: readers, executed_scalars: scalars, executed_non_queries: others } = timing;
  if (readers > 0 || scalars > 0 || others > 0) {
    titles.push(`${readers} reader, ${scalars} scalar, ${others} non-query statements executed`);
  }
  return (
    <td class={`profiler-duration profiler-sql-cell${duplicate ? ' profiler-warning' : ''}`}
      title={titles.filter(Boolean).join(' · ')}>
      {/* The whole cell opens the queries, not just the small count. */}
      <button type="button" class="profiler-action profiler-queries-show"
        aria-label={`${warning ? `${warning}, ` : ''}show ${count} SQL`} onClick={showQueries}>
        {repeated ? <span class="profiler-alert" aria-hidden="true">!</span> :
          duplicate && <span class="profiler-nuclear" aria-hidden="true">!</span>}
        <span class="profiler-count">{count}</span>{' '}
        {formatDuration(timing.sql_timings_duration_milliseconds)}
      </button>
    </td>
  );
}

// Cache reads report hits and misses; other calls have neither.
function hitCounts(timing, name) {
  const reads = (timing.members ?? [timing])
    .flatMap(step => step.custom_timings?.[name] ?? []).filter(call => call.hits != null);
  if (!reads.length) return '';
  const sum = field => reads.reduce((total, call) => total + call[field], 0);
  const hits = sum('hits'), misses = sum('misses');
  return ` (${hits} hit${hits === 1 ? '' : 's'}, ${misses} miss${misses === 1 ? '' : 'es'})`;
}

function CustomTimingCell({ timing, name }) {
  const stats = timing.custom_timing_stats?.[name];
  if (!stats) return <td />;
  const count = stats.count ?? timing.custom_timings[name].length;
  return (
    <td class="profiler-duration"
      title={`${count} ${timingLabel(name)}${hitCounts(timing, name)} in ${formatDuration(stats.duration)} ms, excluding children`}>
      <span class="profiler-count">{count}</span>{' '}{formatDuration(stats.duration)}
    </td>
  );
}

function TimingRow({ timing, page, onShowQueries, flagged, member = false, showTrivial }) {
  const [expanded, setExpanded] = useState(false);
  const name = timing.name ?? '';
  const label = name.length > 45 ? name.slice(0, 45) + '...' : name;
  const { members } = timing;
  return (
    <>
      <tr class={member ? 'profiler-member' : timing.is_trivial ? 'profiler-trivial' : undefined}
        data-timing-id={members ? undefined : timing.id}>
        <td class="profiler-label" title={name}>
          <span class="profiler-indent">{'\u00a0'.repeat((timing.depth ?? 0) + (member ? 1 : 0))}</span>{' '}
          {members ? (
            <button type="button" class="profiler-action profiler-group" aria-expanded={expanded}
              onClick={() => setExpanded(!expanded)}>
              <span aria-hidden="true">{expanded ? '▾' : '▸'}</span>{' '}
              <span class="profiler-label">{label}</span> ×{members.length}
            </button>
          ) : label}
        </td>
        <td class="profiler-duration" title="Duration of this step without its children (ms)">
          {formatDuration(timing.duration_without_children_milliseconds)}
        </td>
        <td class="profiler-duration profiler-duration-with-children" title="Duration of this step and its children (ms)">
          {formatDuration(timing.duration_milliseconds)}
        </td>
        <td class="profiler-duration time-from-start" title="Time since profiling started (ms)">
          +{formatOffset(timing.start_milliseconds)}
        </td>
        {page.has_sql_timings && <SqlCell timing={timing} onShowQueries={onShowQueries} flagged={flagged} />}
        {page.custom_timing_names?.map(name => <CustomTimingCell key={name} timing={timing} name={name} />)}
      </tr>
      {expanded && (!timing.is_trivial || showTrivial) && members?.map(child => (
        <TimingRow key={child.id} timing={child} page={page} onShowQueries={onShowQueries} flagged={flagged} member />
      ))}
    </>
  );
}

// Round trips only add information when batching or caching makes them
// differ from the number of queries or commands.
function RoundTrips({ trips, count }) {
  if (!(trips > 0) || trips === count) return null;
  return <> · {trips} round trip{trips === 1 ? '' : 's'}</>;
}

function TimingSummary({ page, timings, onShowQueries, hiddenSql, reveal }) {
  const total = page.duration_milliseconds;
  const sqlTime = page.duration_milliseconds_in_sql;
  return (
    <div class="profiler-timings-summary">
      {page.has_sql_timings && (
        <span title="Cached and local queries add no round trips">
          {page.sql_count > 0 ? (
            <button type="button" class="profiler-action profiler-all-sql" onClick={event => onShowQueries({}, event.currentTarget)}>
              <strong>{page.sql_count}</strong> SQL
            </button>
          ) : <><strong>0</strong> SQL</>}
          {page.cached_sql_count > 0 && ` (${page.cached_sql_count} cached)`}
          <RoundTrips trips={page.db_round_trips} count={page.sql_count} />
          {' · '}{formatDuration(sqlTime)} ms · {formatPercentage(sqlTime, total)}%
        </span>
      )}
      {timings.map(name => {
        const stats = page.custom_timing_stats[name];
        const { count, duration, hits, misses, round_trips: trips } = stats;
        // The column already has the calls and their time. Only add the hit rate.
        if (hits != null) return (
          <span key={name}
            title={`${count} calls · ${formatDuration(duration)} ms · ${formatPercentage(duration, total)}%`}>
            <strong>{hits}/{hits + misses}</strong> {timingLabel(name)} hits
          </span>
        );
        return (
          <span key={name}>
            <strong>{count}</strong> {timingLabel(name)}
            <RoundTrips trips={trips} count={count} />
            {' · '}{formatDuration(duration)} ms · {formatPercentage(duration, total)}%
          </span>
        );
      })}
      {hiddenSql > 0 && (
        <button type="button" class="profiler-action profiler-hidden-sql" onClick={reveal}>
          {hiddenSql} SQL hidden in trivial steps
        </button>
      )}
    </div>
  );
}

function CustomFields({ fields }) {
  if (!fields || !Object.keys(fields).length) return null;
  return (
    <>
      <p class="custom-fields-title">Snapshot custom fields</p>
      <table class="profiler-timings">
        <tbody>
          {Object.entries(fields).map(([key, value]) => (
            <tr key={key}>
              <td class="profiler-label">{key}</td>
              <td class="profiler-label">{String(value)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </>
  );
}

export function TimingDetails({ page, options, onShowQueries, onClose }) {
  const { rows, hiddenSql, warnings, flagged } = useMemo(() => timingRows(page), [page]);
  const [expanded, setExpanded] = useState(() => !!(options.showTrivial || options.showChildrenTime));
  const toggle = useRef(null);
  const timings = page.custom_timing_names || [];
  const timeline = useMemo(() => clientTimeline(page.client_timings ?
    getClientTimings(page.client_timings, { paint: page.id === options.currentId }) : []), [page, options]);
  // Work out what "show more" would add from the rows we render: the server's
  // trivial flag is set even when nothing is trivial.
  const allTrivial = !!page.has_all_trivial_timings || rows.every(row => row.is_trivial);
  // Count steps only: browsers report a dozen near-zero client events that
  // would inflate the number without telling you much.
  const hiddenSteps = allTrivial ? 0 : rows.filter(row => row.is_trivial).length;
  const hiddenEvents = timeline.segments.length > 0;
  const hasTotals = rows.some(row =>
    formatDuration(row.duration_milliseconds) !== formatDuration(row.duration_without_children_milliseconds));
  const showTrivial = expanded || allTrivial;
  function reveal() {
    toggle.current?.focus({ preventScroll: true });
    setExpanded(true);
  }

  return (
    <>
      <div class="profiler-info">
        <span class="profiler-name" title={page.name}>
          {page.name}
        </span>
        <span class="profiler-overall-duration">{formatDuration(page.duration_milliseconds)} ms</span>
        <span class="profiler-server-time"
          title={`${page.machine_name} on ${renderDate(page.started_formatted, { utc: true })}`}>
          {onClose ? renderDate(page.started_formatted, { timeOnly: true }) :
            `${page.machine_name} on ${renderDate(page.started_formatted)}`}
        </span>
        {onClose && (
          <button type="button" class="profiler-action profiler-close" aria-label="Close details" title="Close (Esc)"
            onClick={onClose}>×</button>
        )}
      </div>
      <div class="profiler-output" data-show-trivial={showTrivial} data-show-children={expanded}>
        {(page.has_sql_timings || timings.length > 0) && (
          <TimingSummary page={page} timings={timings} onShowQueries={onShowQueries}
            hiddenSql={showTrivial ? 0 : hiddenSql} reveal={reveal} />
        )}
        {warnings.map(({ label, queryKeys }, index) => (
          <button type="button" class="profiler-action profiler-n-plus-one"
            onClick={event => onShowQueries({ queryKeys }, event.currentTarget)}>
            <strong>Possible N+1{warnings.length > 1 && ` #${index + 1}`}</strong> · {queryKeys.size} similar queries{label && ` in ${label}`}
          </button>
        ))}
        <table class="profiler-timings">
          <thead>
            <tr>
              <th>Event</th>
              <th title="Duration without child steps (ms)">Self</th>
              <th class="profiler-duration-with-children" title="Duration including child steps (ms)">Total</th>
              <th class="time-from-start" title="Time since profiling started (ms)">Start</th>
              {page.has_sql_timings && <th title="Queries and their duration (ms)">SQL</th>}
              {timings.map(name => (
                <th key={name} title={`${timingLabel(name)} calls and their duration (ms)`}>{timingLabel(name)}</th>
              ))}
            </tr>
          </thead>
          <tbody>
            {rows.map(timing => (
              <TimingRow key={timing.id} timing={timing} page={page} onShowQueries={onShowQueries}
                flagged={flagged} showTrivial={showTrivial} />
            ))}
          </tbody>
        </table>
        {timeline.groups.length > 0 && <ClientTimings timeline={timeline} expanded={expanded} />}
        <CustomFields fields={page.custom_fields} />
      </div>
      <div class="profiler-actions">
        {(hiddenSteps > 0 || hiddenEvents || hasTotals) && (
          <button ref={toggle} type="button" class="profiler-action profiler-toggle-details" aria-expanded={expanded}
            title={`Rows under ${page.trivial_duration_threshold_milliseconds ?? 2} ms and time including child steps`}
            onClick={() => setExpanded(!expanded)}>
            <span class="profiler-chevron" aria-hidden="true" />
            {expanded ? 'Show less' : hiddenSteps > 0 ? `Show ${hiddenSteps} more` : 'Show more'}
          </button>
        )}
        <ActionLinks page={page} options={options} />
      </div>
    </>
  );
}
