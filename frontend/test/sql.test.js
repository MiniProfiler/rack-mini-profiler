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
