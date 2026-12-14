// Fold only consecutive leaf siblings. Keep the original nodes for expansion and
// SQL selection; the aggregate is a presentation row, never part of the trace.
function fold(members, threshold) {
  const first = members[0];
  const sum = field => members.reduce((total, step) => total + (step[field] ?? 0), 0);
  const duration = sum('duration_milliseconds');
  const sqlCount = members.reduce((total, step) => total + (step.sql_timings?.length ?? 0), 0);
  const stats = Object.create(null);
  for (const member of members) {
    for (const [name, value] of Object.entries(member.custom_timing_stats ?? {})) {
      const total = stats[name] ??= { count: 0, duration: 0 };
      total.count += value.count ?? member.custom_timings?.[name]?.length ?? 0;
      total.duration += value.duration;
    }
  }
  return {
    id: first.id, name: first.name, depth: first.depth, start_milliseconds: first.start_milliseconds,
    duration_milliseconds: duration,
    duration_without_children_milliseconds: sum('duration_without_children_milliseconds'),
    sql_timings_duration_milliseconds: sum('sql_timings_duration_milliseconds'),
    has_duplicate_sql_timings: members.some(step => step.has_duplicate_sql_timings),
    executed_readers: sum('executed_readers'), executed_scalars: sum('executed_scalars'),
    executed_non_queries: sum('executed_non_queries'), custom_timing_stats: stats,
    is_trivial: !sqlCount && duration < threshold,
    members, sqlCount,
  };
}

export function timingRows(page) {
  const rows = [];
  const names = new Map();
  const threshold = page.trivial_duration_threshold_milliseconds ?? 2;
  let hiddenSql = 0;
  function visit(step) {
    const index = rows.length;
    rows.push(step);
    if (step !== page.root) names.set(step.id, step.name);
    const children = step.children ?? [];
    let visibleChild = false;
    for (let i = 0; i < children.length;) {
      const first = children[i];
      let end = i + 1;
      if (first.name && !first.children?.length) {
        while (end < children.length && children[end].name === first.name && !children[end].children?.length) end++;
      }
      if (end === i + 1) {
        if (visit(first)) visibleChild = true;
      } else {
        const members = children.slice(i, end);
        const group = fold(members, first.trivial_duration_threshold_milliseconds ?? threshold);
        for (const member of members) names.set(member.id, member.name);
        rows.push(group);
        if (!group.is_trivial) visibleChild = true;
      }
      i = end;
    }
    // Don't orphan a visible group under a hidden sub-millisecond parent.
    if (step.is_trivial && visibleChild) rows[index] = { ...step, is_trivial: false };
    if (rows[index].is_trivial) hiddenSql += step.sql_timings?.length ?? 0;
    return !rows[index].is_trivial;
  }
  visit(page.root);

  const flagged = new Set();
  const warnings = (page.n_plus_one ?? []).map(({ queries }) => {
    const labels = new Set();
    const queryKeys = new Set();
    for (const [id, index] of queries) {
      flagged.add(id);
      labels.add(names.get(id));
      queryKeys.add(`${id}:${index}`);
    }
    const label = labels.size === 1 ? labels.values().next().value : null;
    return { label, queryKeys };
  });
  return { rows, hiddenSql, warnings, flagged };
}
