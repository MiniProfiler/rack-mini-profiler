import assert from 'node:assert/strict';
import test from 'node:test';
import { timingRows } from '../timing-rows.js';

function leaf(id, name = 'book') {
  return {
    id, name, depth: 1, start_milliseconds: id, duration_milliseconds: 1,
    duration_without_children_milliseconds: 1, is_trivial: true, children: [],
    custom_timing_stats: { redis: { count: 5, duration: 0.25 } },
  };
}

test('folds adjacent leaf siblings only, preserving order, start time and custom totals', () => {
  const root = { id: 0, children: [
    leaf(1), leaf(2), { ...leaf(3), children: [leaf(4)] }, leaf(5), leaf(6, 'other'), leaf(7),
  ] };
  const original = structuredClone(root);
  const { rows } = timingRows({ root });
  assert.deepEqual(rows.map(row => row.id), [0, 1, 3, 4, 5, 6, 7]);
  const group = rows[1];
  assert.equal(group.start_milliseconds, 1);
  assert.equal(group.duration_milliseconds, 2);
  assert.equal(group.duration_without_children_milliseconds, 2);
  assert.equal(group.is_trivial, false);
  assert.deepEqual(group.custom_timing_stats.redis, { count: 10, duration: 0.5 });
  assert.deepEqual(root, original);
  assert.equal(timingRows({ root, trivial_duration_threshold_milliseconds: 3 }).rows[1].is_trivial, true);
});

test('fast SQL groups keep their ancestors visible without counting folded members as hidden', () => {
  const sql = id => ({ ...leaf(id), sql_timings: [{}], sql_timings_duration_milliseconds: 0.125 });
  const root = { ...leaf(0), children: [sql(1), sql(2), { ...sql(3), name: 'load' }] };
  const { rows, hiddenSql } = timingRows({ root, trivial_duration_threshold_milliseconds: 10 });
  assert.equal(rows[0].is_trivial, false);
  assert.equal(rows[1].is_trivial, false);
  assert.equal(rows[1].sqlCount, 2);
  assert.equal(rows[1].sql_timings_duration_milliseconds, 0.25);
  assert.equal(hiddenSql, 1);
});
