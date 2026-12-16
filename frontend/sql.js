export function renderExecuteType(typeId) {
  return ['None', 'NonQuery', 'Scalar', 'Reader'][typeId];
}

export function formatParameters(parameters) {
  return (parameters ?? []).map(([name, value]) => `[${name}, ${value}]`).join(', ');
}

export function getSqlTimingsCount(root) {
  let count = root.sql_timings?.length ?? 0;
  for (const child of root.children ?? []) count += getSqlTimingsCount(child);
  return count;
}

function rowClass({ duration_milliseconds: duration, cached }) {
  if (duration > 400) return 'very-very-slow';
  if (duration > 200) return 'very-slow';
  if (duration > 50) return 'slow';
  if (cached) return 'cached';
}

function byStart(a, b) {
  return a.start_milliseconds - b.start_milliseconds;
}

// Only attribute time to a step when none of its children were running.
function exclusiveIntervals(timing) {
  const intervals = [];
  let start = timing.start_milliseconds ?? 0;
  const finish = start + timing.duration_milliseconds;
  for (const child of [...(timing.children ?? [])].sort(byStart)) {
    if (child.start_milliseconds >= finish) break;
    if (child.start_milliseconds > start) {
      intervals.push([start, child.start_milliseconds]);
    }
    start = Math.max(start, child.start_milliseconds + child.duration_milliseconds);
  }
  if (start < finish) intervals.push([start, finish]);
  return intervals;
}

function sqlGap(start, finish, steps) {
  let topReason = steps.length ? { name: steps[0].name, duration: 0 } : null;
  if (start >= finish) {
    return { start, finish, duration: (finish - start).toFixed(2), topReason };
  }
  for (const { name, intervals, minStart, maxEnd } of steps) {
    if (maxEnd <= start || minStart >= finish) continue;
    let lo = 0;
    if (intervals.length > 8) {
      let hi = intervals.length;
      while (lo < hi) {
        const mid = (lo + hi) >>> 1;
        if (intervals[mid][1] <= start) lo = mid + 1;
        else hi = mid;
      }
    }
    let duration = 0;
    for (let i = lo; i < intervals.length; i++) {
      const [from, to] = intervals[i];
      if (from >= finish) break;
      if (to <= start) continue;
      duration += Math.max(0, Math.min(finish, to) - Math.max(start, from));
    }
    if (duration > topReason.duration) {
      topReason = { name, duration };
    } else if (name === topReason.name) {
      topReason.duration += duration;
    }
  }
  return { start, finish, duration: (finish - start).toFixed(2), topReason };
}

// Compare full traces, even when the previous row is itself folded. Never
// hide the call site or replace just one or two lines with a disclosure.
function traceFold(frames, previous) {
  let count = 0;
  const limit = Math.min(frames.length - 1, previous.length);
  while (count < limit && frames[frames.length - 1 - count] === previous[previous.length - 1 - count]) {
    count++;
  }
  if (count >= 3) return { count, prefix: frames.slice(0, -count).join('\n') };
}

export function getSqlTimings(root) {
  const queries = [];
  const steps = [];
  function visit(timing) {
    const intervals = exclusiveIntervals(timing);
    steps.push({
      name: timing.name,
      intervals,
      minStart: intervals.length ? intervals[0][0] : Infinity,
      maxEnd: intervals.length ? intervals[intervals.length - 1][1] : -Infinity,
    });
    for (const [index, query] of (timing.sql_timings ?? []).entries()) {
      queries.push({
        ...query,
        query_key: `${timing.id}:${index}`,
        parent_timing_id: query.parent_timing_id ?? timing.id,
        parent_timing_name: timing.name,
        row_class: rowClass(query),
      });
    }
    for (const child of timing.children ?? []) visit(child);
  }
  visit(root);
  queries.sort(byStart);

  let end = 0;
  let previousFrames = [];
  for (const query of queries) {
    const frames = query.stack_trace_snippet?.replace(/\r?\n$/, '').split(/\r?\n/) ?? [];
    query.traceFold = traceFold(frames, previousFrames);
    previousFrames = frames;
    query.prevGap = sqlGap(end, query.start_milliseconds, steps);
    end = query.start_milliseconds + query.duration_milliseconds;
  }
  if (queries.length) {
    queries[queries.length - 1].nextGap = sqlGap(end, root.duration_milliseconds, steps);
  }
  return queries;
}

const entities = { amp: '&', lt: '<', gt: '>', quot: '"', '#39': "'", '#x27': "'", '#x2F': '/' };

// Undo ERB::Util.html_escape once, leaving entity-like text in the query intact.
export function decodeCommand(command) {
  return command.replace(/&(amp|lt|gt|quot|#39|#x27|#x2F);/g, (_, entity) => entities[entity]);
}
