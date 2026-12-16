import { useMemo, useRef, useState } from 'preact/hooks';
import { timingRows } from './timing-rows.js';
import { formatDuration, getClientTimings, renderDate } from './format.js';
import { More } from './more.jsx';

function percentage(duration, total) {
  return formatDuration(total ? duration / total * 100 : 0);
}

function timingLabel(name) {
  return name.toLowerCase() === 'redis' ? 'Redis' : name;
}

function ActionLinks({ page, options }) {
  const { path, snapshotGroup, snapshotsSupported, flamegraphsSupported } = options;
  const id = encodeURIComponent(page.id);
  return (
    <>
      {snapshotsSupported && <a class="profiler-snapshots-page-link" href={`${path}snapshots`}>snapshots</a>}
      {flamegraphsSupported && (
        <a class="profiler-flamegraphs-page-link" href={`${path}flamegraphs`}>flamegraph history</a>
      )}
      {page.has_flamegraph && (
        <a href={`${path}flamegraph?id=${id}`} class="profiler-show-flamegraph" target="_blank" rel="noopener noreferrer">flamegraph</a>
      )}
      {page.has_memory_report && (
        <a href={`${path}memory?id=${id}`} class="profiler-show-memory" target="_blank" rel="noopener noreferrer">memory</a>
      )}
      <a href={`${path}results?id=${id}`} class="profiler-share-profiler-results" target="_blank" rel="noopener noreferrer">share</a>
      <More page={page} path={path} group={snapshotGroup} />
    </>
  );
}

function SqlCells({ timing, onShowQueries, flagged }) {
  const count = timing.sqlCount ?? timing.sql_timings?.length;
  if (!count) return <td colSpan={2} />;
  function showQueries(event) {
    const timingIds = new Set((timing.members ?? [timing]).map(step => String(step.id)));
    onShowQueries({ timingIds }, event.currentTarget);
  }
  const duplicate = timing.has_duplicate_sql_timings;
  const repeated = timing.members ? timing.members.some(step => flagged.has(step.id)) : flagged.has(timing.id);
  let title = repeated ? 'Possible N+1' : duplicate ? 'Duplicate queries' : '';
  const { executed_readers: readers, executed_scalars: scalars, executed_non_queries: others } = timing;
  if (readers > 0 || scalars > 0 || others > 0) {
    if (title) title += ' · ';
    title += `${readers} reader, ${scalars} scalar, ${others} non-query statements executed`;
  }
  return (
    <>
      <td class={`profiler-duration${duplicate ? ' profiler-warning' : ''}`} title={title}>
        <button type="button" class="profiler-action profiler-queries-show" onClick={showQueries}>
          {repeated ? <span class="profiler-alert" aria-label="Possible N+1">! </span> :
            duplicate && <span class="profiler-nuclear">!</span>}
          {count} <span class="profiler-unit">SQL</span>
        </button>
      </td>
      <td class="profiler-duration" title="aggregate duration of all queries in this step (excludes children)">
        {formatDuration(timing.sql_timings_duration_milliseconds)}
      </td>
    </>
  );
}

function CustomTimingCells({ timing, name }) {
  const stats = timing.custom_timing_stats?.[name];
  if (!stats) return <td colSpan={2} />;
  const label = name.toLowerCase();
  const description = `of all ${label} invocations in this step (excludes children)`;
  return (
    <>
      <td class="profiler-duration" title={`aggregate number ${description}`}>
        {stats.count ?? timing.custom_timings[name].length} {timingLabel(name)}
      </td>
      <td class="profiler-duration" title={`aggregate duration ${description}`}>
        {formatDuration(stats.duration)}
      </td>
    </>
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
        <td class="profiler-duration" title="duration of this step without any children's durations">
          {formatDuration(timing.duration_without_children_milliseconds)}
        </td>
        <td class="profiler-duration profiler-duration-with-children" title="duration of this step and its children">
          {formatDuration(timing.duration_milliseconds)}
        </td>
        <td class="profiler-duration time-from-start" title="time elapsed since profiling started">
          <span class="profiler-unit">+</span>{formatDuration(timing.start_milliseconds)}
        </td>
        {page.has_sql_timings && <SqlCells timing={timing} onShowQueries={onShowQueries} flagged={flagged} />}
        {page.custom_timing_names?.map(name => <CustomTimingCells key={name} timing={timing} name={name} />)}
      </tr>
      {expanded && (!timing.is_trivial || showTrivial) && members?.map(child => (
        <TimingRow key={child.id} timing={child} page={page} onShowQueries={onShowQueries} flagged={flagged} member />
      ))}
    </>
  );
}

function RoundTrips({ count, service }) {
  return <strong>{count} {service} round trip{count === 1 ? '' : 's'}</strong>;
}

function TimingSummary({ page, timings, onShowQueries, hiddenSql, reveal }) {
  const db = page.sql_count > 0 && page.db_round_trips > 0;
  const ordered = [...timings].sort((a, b) =>
    Number(page.custom_timing_stats[b].round_trips > 0) - Number(page.custom_timing_stats[a].round_trips > 0));
  return (
    <div class="profiler-timings-summary">
      {page.has_sql_timings && (
        <span title={`${formatDuration(page.duration_milliseconds_in_sql)} ms in SQL · Cached and local queries add no round trips`}>
          {db && <><RoundTrips count={page.db_round_trips} service="DB" /> · </>}
          {page.sql_count > 0 ? (
            <button type="button" class="profiler-action profiler-all-sql" onClick={event => onShowQueries({}, event.currentTarget)}>
              {page.sql_count} SQL
            </button>
          ) : <strong>0 SQL</strong>}
          {page.cached_sql_count > 0 && ` (${page.cached_sql_count} cached)`}
          {' · '}{percentage(page.duration_milliseconds_in_sql, page.duration_milliseconds)}%
        </span>
      )}
      {ordered.map(name => {
        const { count, duration, round_trips: trips } = page.custom_timing_stats[name];
        return (
          <span key={name} title={`${formatDuration(duration)} ms in ${name}`}>
            {trips > 0 ? (
              <><RoundTrips count={trips} service={timingLabel(name)} /> · {count} command{count === 1 ? '' : 's'}</>
            ) : <strong>{count} {timingLabel(name)}</strong>}
            {' · '}{percentage(duration, page.duration_milliseconds)}%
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

function ClientTimings({ rows }) {
  return (
    <table class="profiler-timings profiler-client-timings">
      <thead>
        <tr>
          <th>Client event</th>
          <th>Duration (ms)</th>
          <th>Start (ms)</th>
        </tr>
      </thead>
      <tbody>
        {rows.map(row => (
          <tr class={row.isTrivial ? 'profiler-trivial' : undefined}>
            <td class="profiler-label">{row.name}</td>
            <td class="profiler-duration">
              {row.duration != null && row.duration >= 0 && formatDuration(row.duration)}
            </td>
            <td class="profiler-duration time-from-start">
              <span class="profiler-unit">+</span>{formatDuration(row.start)}
            </td>
          </tr>
        ))}
      </tbody>
    </table>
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

export function TimingDetails({ page, options, onShowQueries }) {
  const { rows, hiddenSql, warnings, flagged } = useMemo(() => timingRows(page), [page]);
  const [showTrivial, setShowTrivial] = useState(() =>
    options.showTrivial || !!page.has_all_trivial_timings || rows.every(row => row.is_trivial));
  const [showChildren, setShowChildren] = useState(options.showChildrenTime);
  const trivialToggle = useRef(null);
  function reveal() {
    trivialToggle.current?.focus({ preventScroll: true });
    setShowTrivial(true);
  }
  const timings = page.custom_timing_names || [];
  const clientRows = page.client_timings ? getClientTimings(page.client_timings) : [];

  return (
    <>
      <div class="profiler-info">
        <span class="profiler-name" title={page.name}>
          {page.name}
        </span>
        <span class="profiler-overall-duration">{formatDuration(page.duration_milliseconds)} ms</span>
        <span class="profiler-server-time" title={renderDate(page.started_formatted, { utc: true })}>
          {page.machine_name} on {renderDate(page.started_formatted)}
        </span>
      </div>
      <div class="profiler-output" data-show-trivial={showTrivial} data-show-children={showChildren}>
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
              <th title="Duration without child steps">Self (ms)</th>
              <th class="profiler-duration-with-children">With children (ms)</th>
              <th class="time-from-start">Start (ms)</th>
              {page.has_sql_timings && <th colSpan={2}>SQL (ms)</th>}
              {timings.map(name => <th key={name} colSpan={2}>{timingLabel(name)} (ms)</th>)}
            </tr>
          </thead>
          <tbody>
            {rows.map(timing => (
              <TimingRow key={timing.id} timing={timing} page={page} onShowQueries={onShowQueries}
                flagged={flagged} showTrivial={showTrivial} />
            ))}
          </tbody>
        </table>
        {page.client_timings && <ClientTimings rows={clientRows} />}
        <CustomFields fields={page.custom_fields} />
      </div>
      <div class="profiler-actions">
        <button type="button" class="profiler-action profiler-toggle-duration-with-children" aria-pressed={showChildren}
          onClick={() => setShowChildren(!showChildren)}>
          {showChildren ? 'hide' : 'show'} time with children
        </button>
        {(page.has_trivial_timings || hiddenSql > 0 || clientRows.some(row => row.isTrivial)) && (
          <button ref={trivialToggle} type="button" class="profiler-action profiler-toggle-trivial" aria-pressed={showTrivial}
            title={`Toggle rows under ${page.trivial_duration_threshold_milliseconds ?? 2} ms`}
            onClick={() => setShowTrivial(!showTrivial)}>
            {showTrivial ? 'hide' : 'show'} trivial
          </button>
        )}
        <ActionLinks page={page} options={options} />
      </div>
    </>
  );
}
