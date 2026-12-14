import { useState } from 'preact/hooks';
import { formatDuration, getClientTimings, renderDate } from './format.js';
import { More } from './more.jsx';

function percentage(duration, total) {
  return formatDuration(total ? duration / total * 100 : 0);
}

function timingLabel(name) {
  return name.toLowerCase() === 'redis' ? 'Redis' : name;
}

function ActionLinks({ page, path }) {
  const id = encodeURIComponent(page.id);
  return (
    <>
      <a class="profiler-snapshots-page-link" href={`${path}snapshots`}>snapshots</a>
      {page.has_flamegraph && (
        <a href={`${path}flamegraph?id=${id}`} class="profiler-show-flamegraph" target="_blank">flamegraph</a>
      )}
      <a href={`${path}results?id=${id}`} class="profiler-share-profiler-results" target="_blank">share</a>
      <More page={page} path={path} />
    </>
  );
}

function SqlCells({ timing, onShowQueries }) {
  if (!timing.has_sql_timings) return <td colSpan={2} />;
  const duplicate = timing.has_duplicate_sql_timings;
  let title = duplicate ? 'duplicate queries detected - ' : '';
  const { executed_readers: readers, executed_scalars: scalars, executed_non_queries: others } = timing;
  if (readers > 0 || scalars > 0 || others > 0) {
    title += `${readers} reader, ${scalars} scalar, ${others} non-query statements executed`;
  }
  return (
    <>
      <td class={`profiler-duration${duplicate ? ' profiler-warning' : ''}`} title={title}>
        <button type="button" class="profiler-action profiler-queries-show" onClick={event => onShowQueries(timing.id, event.currentTarget)}>
          {duplicate && <span class="profiler-nuclear">!</span>}
          {timing.sql_timings.length} <span class="profiler-unit">SQL</span>
        </button>
      </td>
      <td class="profiler-duration" title="aggregate duration of all queries in this step (excludes children)">
        {formatDuration(timing.sql_timings_duration_milliseconds)}
      </td>
    </>
  );
}

function CustomTimingCells({ timing, name }) {
  const invocations = timing.custom_timings?.[name];
  if (!invocations) return <td colSpan={2} />;
  const label = name.toLowerCase();
  const description = `of all ${label} invocations in this step (excludes children)`;
  return (
    <>
      <td class="profiler-duration" title={`aggregate number ${description}`}>
        {invocations.length} {timingLabel(name)}
      </td>
      <td class="profiler-duration" title={`aggregate duration ${description}`}>
        {formatDuration(timing.custom_timing_stats[name].duration)}
      </td>
    </>
  );
}

function TimingRows({ timing, page, onShowQueries }) {
  const name = timing.name ?? '';
  const truncate = name.length > 45;
  return (
    <>
      <tr class={timing.is_trivial ? 'profiler-trivial' : undefined} data-timing-id={timing.id}>
        <td class="profiler-label" title={name}>
          <span class="profiler-indent">{'\u00a0'.repeat(timing.depth)}</span>{' '}
          {truncate ? `${name.slice(0, 45)}...` : name}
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
        {page.has_sql_timings && <SqlCells timing={timing} onShowQueries={onShowQueries} />}
        {page.custom_timing_names?.map(name => <CustomTimingCells key={name} timing={timing} name={name} />)}
      </tr>
      {timing.children?.map(child => (
        <TimingRows key={child.id} timing={child} page={page} onShowQueries={onShowQueries} />
      ))}
    </>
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

export function TimingDetails({ page, options, onShowQueries, onClose }) {
  const [showTrivial, setShowTrivial] = useState(options.showTrivial || !!page.has_all_trivial_timings);
  const [showChildren, setShowChildren] = useState(options.showChildrenTime);
  const timings = page.custom_timing_names || [];
  const clientRows = page.client_timings ? getClientTimings(page.client_timings) : [];

  return (
    <>
      <div class="profiler-info">
        <span class="profiler-name" title={page.name}>
          {page.name}
        </span>
        <span class="profiler-overall-duration">{formatDuration(page.duration_milliseconds)} ms</span>
        <span class="profiler-server-time">{page.machine_name} on {renderDate(page.started_formatted)}</span>
        {onClose && (
          <button type="button" class="profiler-action profiler-popup-close" aria-label="Close details"
            title="Close" onClick={onClose}>×</button>
        )}
      </div>
      <div class="profiler-output" data-show-trivial={showTrivial} data-show-children={showChildren}>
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
            <TimingRows timing={page.root} page={page} onShowQueries={onShowQueries} />
          </tbody>
        </table>
        {(page.has_sql_timings || timings.length > 0) && (
          <div class="profiler-timings-summary">
            {page.has_sql_timings && (
              <span title={`${formatDuration(page.duration_milliseconds_in_sql)} ms in SQL`}>
                <strong>{page.sql_count} SQL</strong>{page.cached_sql_count > 0 && ` (${page.cached_sql_count} cached)`}
                {' · '}{percentage(page.duration_milliseconds_in_sql, page.duration_milliseconds)}%
              </span>
            )}
            {timings.map(name => {
              const { count, duration } = page.custom_timing_stats[name];
              return (
                <span key={name} title={`${formatDuration(duration)} ms in ${name}`}>
                  <strong>{count} {timingLabel(name)}</strong> · {percentage(duration, page.duration_milliseconds)}%
                </span>
              );
            })}
          </div>
        )}
        {page.client_timings && <ClientTimings rows={clientRows} />}
        <CustomFields fields={page.custom_fields} />
      </div>
      <div class="profiler-actions">
        <button type="button" class="profiler-action profiler-toggle-duration-with-children" aria-pressed={showChildren}
          onClick={() => setShowChildren(!showChildren)}>
          {showChildren ? 'hide' : 'show'} time with children
        </button>
        {(page.has_trivial_timings || clientRows.some(row => row.isTrivial)) && (
          <button type="button" class="profiler-action profiler-toggle-trivial" aria-pressed={showTrivial}
            title={`Toggle rows under ${page.trivial_duration_threshold_milliseconds ?? 2} ms`}
            onClick={() => setShowTrivial(!showTrivial)}>
            {showTrivial ? 'hide' : 'show'} trivial
          </button>
        )}
        <ActionLinks page={page} path={options.path} />
      </div>
    </>
  );
}
