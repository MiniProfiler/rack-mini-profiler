import assert from 'node:assert/strict';
import test from 'node:test';
import { clientTimeline } from '../client-timeline.js';

const row = (name, start, duration = 0) => ({ name, start, duration });

test('phases skip missing events and run to the next available boundary', () => {
  const { total, segments } = clientTimeline([
    row('Navigation', 0), row('Response', 40, 5), row('Dom Content Loaded Event', 90), row('Load Event', 100, 4),
  ]);
  assert.equal(total, 104);
  assert.deepEqual(segments.map(({ key, start, end }) => [key, start, end]),
    [['network', 0, 40], ['parsing', 40, 90], ['load', 90, 104]]);
});

test('nearby milestones share a label and far ones keep their own', () => {
  const { milestones } = clientTimeline([
    row('Navigation', 0), row('Response', 100), row('First paint', 102), row('Dom Content Loaded Event', 500),
    row('Load Event', 1000),
  ]);
  assert.deepEqual(milestones.map(({ labels, values }) => [labels, values]), [
    [['Response', 'First paint'], [100, 102]],
    [['DOM ready'], [500]],
    [['Load'], [1000]],
  ]);
});

test('probes are listed on their own and never drawn as phases', () => {
  const { segments, milestones, groups } = clientTimeline([row('render chart', 12, 30), row('Response', 5)]);
  assert.deepEqual(segments, []);
  assert.deepEqual(milestones, []);
  assert.deepEqual(groups.map(({ title, events }) => [title, events.map(event => event.label)]),
    [['Network', ['Response']], ['Probes', ['render chart']]]);
  assert.deepEqual(clientTimeline([]), { total: 0, segments: [], milestones: [], groups: [] });
});

test('phases with no duration are left out of the bar and legend', () => {
  const { segments } = clientTimeline([
    row('Navigation', 0), row('Request', 0), row('Response', 30), row('Dom Content Loaded Event', 60), row('Load Event', 60),
  ]);
  assert.deepEqual(segments.map(segment => segment.key), ['server', 'parsing']);
});
