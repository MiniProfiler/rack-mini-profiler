import assert from 'node:assert/strict';
import test from 'node:test';
import {
  decodeCommand, formatParameters, getSqlTimings, getSqlTimingsCount, renderExecuteType,
} from '../sql.js';

test('queries are ordered by start and gaps use exclusive step time without changing the page', () => {
  const root = {
    name: 'request', start_milliseconds: 0, duration_milliseconds: 30,
    sql_timings: [{ start_milliseconds: 24, duration_milliseconds: 3 }],
    children: [{
      name: 'load', id: 'child', start_milliseconds: 2, duration_milliseconds: 12,
      sql_timings: [{ start_milliseconds: 10, duration_milliseconds: 1 }],
    }],
  };
  const original = structuredClone(root);
  assert.equal(getSqlTimingsCount(root), 2);
  const [first, last] = getSqlTimings(root);
  assert.equal(first.parent_timing_id, 'child');
  assert.equal(first.parent_timing_name, 'load');
  assert.deepEqual(first.prevGap, {
    start: 0, finish: 10, duration: '10.00', topReason: { name: 'load', duration: 8 },
  });
  assert.equal(first.nextGap, undefined);
  assert.deepEqual(last.prevGap, {
    start: 11, finish: 24, duration: '13.00', topReason: { name: 'request', duration: 10 },
  });
  assert.equal(last.nextGap.duration, '3.00');
  assert.deepEqual(root, original);
});

test('only folds consecutive matching tails in display order, always keeping the call site', () => {
  const traces = [
    'first\na\nb\nc\n', 'second\r\nunique\r\na\r\nb\r\nc\r\n', 'second\nunique\na\nb\nc',
    'third\nA\nb\nc', 'third\nA\nb\nd', null, 'third\nA\nb\nd', 'b\nd', 'b\nd',
  ];
  const sql_timings = traces.map((stack_trace_snippet, i) => ({
    start_milliseconds: i, duration_milliseconds: 1, stack_trace_snippet,
  })).reverse();
  const rows = getSqlTimings({ duration_milliseconds: 10, sql_timings });
  assert.deepEqual(rows.map(row => row.stack_trace_snippet), traces);
  assert.deepEqual(rows.map(row => row.traceFold), [
    undefined, { count: 3, prefix: 'second\nunique' }, { count: 4, prefix: 'second' },
    undefined, undefined, undefined, undefined, undefined, undefined,
  ]);
});

test('slow query thresholds take precedence over cache styling', () => {
  const sql_timings = [50, 200, 400, 401].map((duration_milliseconds, index) => ({
    start_milliseconds: index * 500, duration_milliseconds, cached: true,
  }));
  const rows = getSqlTimings({ duration_milliseconds: 2000, sql_timings });
  assert.deepEqual(rows.map(row => row.row_class), ['cached', 'slow', 'very-slow', 'very-very-slow']);
});

test('decode one ERB layer only and keep bind values as plain text', () => {
  assert.equal(decodeCommand('SELECT &quot;a&quot; &lt; &#39;&amp;lt;&#39;'), `SELECT "a" < '&lt;'`);
  assert.equal(formatParameters(null), '');
  assert.equal(formatParameters([['name', '&lt;'], [null, false], ['id', 0]]), '[name, &lt;], [null, false], [id, 0]');
  assert.deepEqual([0, 1, 2, 3].map(renderExecuteType), ['None', 'NonQuery', 'Scalar', 'Reader']);
});

test('sqlGap handles overlapping queries, duplicate step names, ties, and many intervals identically', () => {
  const children = [];
  for (let i = 0; i < 12; i++) {
    children.push({
      name: i % 2 === 0 ? 'partial' : 'other',
      id: `c${i}`,
      start_milliseconds: i * 10 + 2,
      duration_milliseconds: 4,
      sql_timings: [{ start_milliseconds: i * 10 + 3, duration_milliseconds: 1 }],
    });
  }
  const root = {
    name: 'request', id: 'root', start_milliseconds: 0, duration_milliseconds: 130,
    sql_timings: [
      // Overlaps several following queries so end jumps forward then back.
      { start_milliseconds: 1, duration_milliseconds: 40 },
      // Starts after root finishes so no step overlaps [135, 140].
      { start_milliseconds: 140, duration_milliseconds: 2 },
    ],
    children,
  };
  const rows = getSqlTimings(root);
  assert.equal(rows.length, 14);
  // First query starts at 1; root exclusive [0, 2] covers [0, 1].
  assert.deepEqual(rows[0].prevGap, {
    start: 0, finish: 1, duration: '1.00', topReason: { name: 'request', duration: 1 },
  });
  // Second query starts at 3 while first query ended at 41 (negative gap -> 0 duration on root).
  assert.deepEqual(rows[1].prevGap, {
    start: 41, finish: 3, duration: '-38.00', topReason: { name: 'request', duration: 0 },
  });
  // Third query starts at 13, previous ended at 4 -> gap [4, 13]:
  // partial: [2, 6] => 2ms, [12, 16] => 0ms (wait c1 is 'other' at [12,16] => 1ms); request: [6, 12] => 6ms.
  assert.deepEqual(rows[2].prevGap, {
    start: 4, finish: 13, duration: '9.00', topReason: { name: 'request', duration: 6 },
  });
  // Last query starts at 140 after child 11 query ended at 114 -> gap [114, 140]:
  // request: [116, 130] => 14ms; other: [112, 116] => 2ms.
  assert.deepEqual(rows[13].prevGap, {
    start: 114, finish: 140, duration: '26.00', topReason: { name: 'request', duration: 14 },
  });
  // Trailing gap [142, 130] is negative -> fallback to root with duration 0.
  assert.deepEqual(rows[13].nextGap, {
    start: 142, finish: 130, duration: '-12.00', topReason: { name: 'request', duration: 0 },
  });

  // Duplicate step names accumulate onto topReason, while ties keep the first step.
  const dupRoot = {
    name: 'request', id: 'r', start_milliseconds: 0, duration_milliseconds: 20,
    sql_timings: [{ start_milliseconds: 12, duration_milliseconds: 1 }],
    children: [
      { name: 'dup', id: 'a', start_milliseconds: 0, duration_milliseconds: 4 },
      { name: 'other', id: 'b', start_milliseconds: 4, duration_milliseconds: 4 },
      { name: 'dup', id: 'c', start_milliseconds: 8, duration_milliseconds: 3 },
    ],
  };
  const [dupRow] = getSqlTimings(dupRoot);
  assert.deepEqual(dupRow.prevGap, {
    start: 0, finish: 12, duration: '12.00', topReason: { name: 'dup', duration: 7 },
  });
});
