import assert from 'node:assert/strict';
import test from 'node:test';
import { bundle, loadProfiler } from './helpers.js';

const markup = '<img src=x onerror=alert(1)>';
const tick = () => new Promise(resolve => setTimeout(resolve, 0));
const visible = el => el.ownerDocument.defaultView.getComputedStyle(el).display !== 'none';
const texts = (root, selector) => Array.from(root.querySelectorAll(selector), el => el.textContent.trim());

function makePage({ root, ...fields } = {}) {
  return {
    id: 'a', name: '/posts', machine_name: 'web-1', duration_milliseconds: 50,
    started_formatted: '/Date(1700000000000)/', ...fields,
    root: {
      id: 'root', name: 'GET /posts', depth: 0, start_milliseconds: 0,
      duration_milliseconds: 50, duration_without_children_milliseconds: 20, ...root,
    },
  };
}

test('built bundle is ASCII-only so non-UTF8 host pages do not garble non-ASCII UI text', () => {
  assert.equal(/[^\x00-\x7f]/.test(bundle), false);
});

test('request start time uses the browser locale with UTC in the tooltip', async t => {
  const { document } = await loadProfiler(t, { page: makePage() });
  const time = document.querySelector('.profiler-server-time');
  const start = new Date(1700000000000);
  assert.equal(time.textContent, `web-1 on ${start.toLocaleString()}`);
  assert.equal(time.title, start.toUTCString());
});

test('full results render names and custom fields as text, including entities and zero', async t => {
  const stats = { [markup]: { count: 1, duration: 2 } };
  const page = makePage({
    name: markup, machine_name: `${markup} R&amp;D`,
    custom_timing_names: [markup], custom_timing_stats: stats,
    custom_fields: { [markup]: markup, zero: 0, entity: 'R&amp;D' },
    client_timings: { timings: [{ Name: markup, Start: 1, Duration: 5 }] },
    root: { name: markup, custom_timings: { [markup]: [{}] }, custom_timing_stats: stats },
  });
  const { document } = await loadProfiler(t, { page });
  assert.equal(document.querySelector('img'), null);
  assert.equal(document.querySelector('.profiler-name').title, markup);
  assert.ok(document.querySelector('.profiler-server-time').textContent.includes(`${markup} R&amp;D`));
  assert.deepEqual(texts(document, '.profiler-label'), [markup, markup, markup, markup, 'zero', '0', 'entity', 'R&amp;D']);
  assert.ok(texts(document, '.profiler-timings th').includes(`${markup} (ms)`));
  assert.ok(document.querySelector('.profiler-timings-summary').textContent.includes(markup));
});

const togglePage = makePage({
  has_trivial_timings: true, trivial_duration_threshold_milliseconds: 2,
  client_timings: { timings: [
    { Name: 'Dns', Start: 1, Duration: 0 },
    { Name: 'Response', Start: 5, Duration: 1 },
    { Name: 'Dom Complete', Start: 20, Duration: -1 },
  ] },
  root: { children: [{ id: 'tiny', name: 'tiny step', depth: 1, is_trivial: true, duration_milliseconds: 1 }] },
});

test('trivial server and client rows toggle together; child durations toggle separately', async t => {
  const { document } = await loadProfiler(t, { page: togglePage });
  const trivial = [...document.querySelectorAll('.profiler-trivial')];
  const children = [...document.querySelectorAll('.profiler-duration-with-children')];
  const trivialToggle = document.querySelector('.profiler-toggle-trivial');
  const childrenToggle = document.querySelector('.profiler-toggle-duration-with-children');
  assert.equal(trivial.length, 2);
  assert.equal(children.length, 3);
  assert.equal(trivial.some(visible), false);
  assert.equal(children.some(visible), false);
  assert.deepEqual(texts(document, '.profiler-client-timings tbody td:nth-child(2)'), ['0.0', '1.0', '']);
  trivialToggle.click();
  await tick();
  assert.ok(trivial.every(visible));
  assert.equal(trivialToggle.textContent, 'hide trivial');
  assert.equal(children.some(visible), false);
  childrenToggle.click();
  await tick();
  assert.ok(children.every(visible));
  assert.equal(children[1].textContent, '50.0');
  trivialToggle.click();
  childrenToggle.click();
  await tick();
  assert.equal(trivial.some(visible), false);
  assert.equal(children.some(visible), false);
});

test('round trips lead the timings without replacing query and Redis command totals', async t => {
  const stats = { redis: { count: 50, duration: 5, round_trips: 1 } };
  const page = makePage({
    sql_count: 51, db_round_trips: 2, has_sql_timings: true, duration_milliseconds_in_sql: 10,
    custom_timing_names: ['redis'], custom_timing_stats: stats,
    root: { custom_timings: { redis: [{ commands: 50 }] }, custom_timing_stats: stats },
  });
  const { document } = await loadProfiler(t, { page });
  const summary = document.querySelector('.profiler-output').firstElementChild;
  assert.deepEqual(texts(summary, 'strong'), ['2 DB round trips', '1 Redis round trip']);
  assert.deepEqual(texts(summary, 'span'), ['2 DB round trips · 51 SQL · 20.0%', '1 Redis round trip · 50 commands · 10.0%']);
  assert.ok(texts(document, '.profiler-timings tbody td').includes('50 Redis'));
});

test('omits zero and unknown round trips without hiding SQL or Redis totals', async t => {
  for (const trips of [0, undefined]) {
    const page = makePage({
      sql_count: 1, has_sql_timings: true, db_round_trips: trips, cached_sql_count: 1,
      custom_timing_names: ['redis'], custom_timing_stats: { redis: { count: 2, duration: 1, round_trips: trips } },
    });
    const { document } = await loadProfiler(t, { page });
    const summary = document.querySelector('.profiler-timings-summary').textContent;
    assert.doesNotMatch(summary, /round trip/);
    assert.ok(summary.startsWith('1 SQL (1 cached)'));
    assert.ok(summary.includes('2 Redis'));
  }
});

test('a fast preloaded request never starts with an empty timings table', async t => {
  const step = { is_trivial: true, duration_milliseconds: 0.1 };
  const page = makePage({
    has_trivial_timings: true, has_all_trivial_timings: false, has_sql_timings: true, sql_count: 2,
    root: { ...step, children: [
      { ...step, id: 'books', name: 'Load books', sql_timings: [{}] },
      { ...step, id: 'authors', name: 'Preload authors', sql_timings: [{}] },
      { ...step, id: 'a', name: 'book' }, { ...step, id: 'b', name: 'book' },
    ] },
  });
  const { document } = await loadProfiler(t, { page });
  assert.ok(visible(document.querySelector('tr[data-timing-id=authors]')));
  assert.equal(document.querySelector('.profiler-hidden-sql'), null);
  assert.equal(document.querySelector('.profiler-n-plus-one'), null);
  document.querySelector('.profiler-group').click();
  await tick();
  assert.equal(document.querySelectorAll('.profiler-member').length, 2);
  document.querySelector('.profiler-toggle-trivial').click();
  await tick();
  assert.equal(document.querySelector('.profiler-member'), null);
  assert.match(document.querySelector('.profiler-hidden-sql').textContent, /2 SQL hidden/);
});

test('shared report warnings target matching queries across groups and reset on the SQL total', async t => {
  const children = Array.from({ length: 5 }, (_, i) => ({
    id: `step-${i}`, name: 'books/_book', duration_milliseconds: 2, start_milliseconds: i * 2,
    sql_timings: [{ start_milliseconds: i * 2, duration_milliseconds: 1 }, { start_milliseconds: i * 2 + 1, duration_milliseconds: 1 }],
  }));
  const page = makePage({ has_sql_timings: true, sql_count: 10, root: { children },
    n_plus_one: [0, 1].map(index => ({ queries: children.map(step => [step.id, index]) })),
  });
  const { document } = await loadProfiler(t, { page, setup(window) { window.scrollBy = () => {}; } });
  const warnings = document.querySelectorAll('.profiler-n-plus-one');
  assert.equal(warnings.length, 2);
  for (const [index, warning] of warnings.entries()) {
    warning.click();
    await tick();
    assert.deepEqual([...document.querySelectorAll('.profiler-query-highlight')].map(row => row.dataset.queryKey),
      children.map(step => `${step.id}:${index}`));
  }
  document.querySelector('.profiler-all-sql').click();
  await tick();
  assert.equal(document.querySelector('.profiler-query-highlight'), null);
});

test('fast client events can be revealed even without trivial server steps', async t => {
  const page = makePage({ client_timings: togglePage.client_timings });
  const { document } = await loadProfiler(t, { page });
  document.querySelector('.profiler-toggle-trivial').click();
  await tick();
  assert.ok(visible(document.querySelector('.profiler-client-timings .profiler-trivial')));
});

test('shared results honor the trivial query parameter and initial children setting', async t => {
  const { document } = await loadProfiler(t, {
    page: togglePage, settings: { children: 'true' }, url: 'https://example.test/results?id=a&trivial=1',
  });
  assert.ok(visible(document.querySelector('.profiler-trivial')));
  assert.ok(visible(document.querySelector('.profiler-duration-with-children')));
});

test('SQL decodes ERB escapes once, displays binds as text, and handles redaction and trivial gaps', async t => {
  const page = makePage({
    has_sql_timings: true, sql_count: 2, cached_sql_count: 1, duration_milliseconds_in_sql: 10,
    root: {
      has_sql_timings: true, has_duplicate_sql_timings: true, sql_timings_duration_milliseconds: 10,
      sql_timings: [
        {
          execute_type: 3, start_milliseconds: 1, duration_milliseconds: 5, cached: true, is_duplicate: true,
          formatted_command_string: 'SELECT &quot;u&quot; WHERE name = &#39;&lt;img src=x&gt;&#39; AND tag = &#39;&amp;lt;&#39;',
          parameters: [['name', markup], ['tag', 'R&amp;D'], ['limit', 0]],
          stack_trace_snippet: markup, class_name: markup, row_count: 2,
        },
        { start_milliseconds: 20, duration_milliseconds: 5, formatted_command_string: null },
      ],
    },
  });
  const { document } = await loadProfiler(t, { page });
  assert.equal(document.querySelector('img'), null);
  const [first, redacted] = document.querySelectorAll('.profiler-queries tr[data-timing-id="root"]');
  assert.equal(first.querySelector('code').textContent,
    `SELECT "u" WHERE name = '<img src=x>' AND tag = '&lt;'; [name, ${markup}], [tag, R&amp;D], [limit, 0]`);
  assert.equal(first.querySelector('.profiler-stack-trace').textContent, markup);
  assert.ok(first.querySelector('.cached'));
  assert.ok(first.querySelector('.profiler-info').textContent.includes(`${markup}: 2`));
  assert.equal(redacted.querySelector('.profiler-copy'), null);
  assert.equal(redacted.querySelector('code'), null);
  assert.equal(redacted.querySelector('.query i').textContent, 'Query redacted');
  assert.ok(document.querySelector('.profiler-timings-summary').textContent.includes('·'));
  const gaps = [...document.querySelectorAll('.profiler-gap-info')];
  assert.deepEqual(gaps.map(visible), [false, true, true]);
  assert.ok(gaps[1].textContent.includes('—'));
  document.querySelector('.profiler-toggle-trivial-gaps').click();
  await tick();
  assert.ok(gaps.every(visible));
});

test('renders SQL before a long backtrace and copies just the decoded SQL or captured backtrace', async t => {
  const trace = Array.from({ length: 20 }, (_, i) => `app/models/user.rb:${i + 1}:in \`frame_${i}'\n`).join('');
  const query = {
    formatted_command_string: 'SELECT * FROM users WHERE id &lt; ? AND name = &#39;&amp;lt;&#39;',
    parameters: [['id', 42]], stack_trace_snippet: trace, start_milliseconds: 1, duration_milliseconds: 2,
  };
  const page = makePage({ has_sql_timings: true, root: { sql_timings: [query] } });
  const window = await loadProfiler(t, { page });
  const { document, navigator, Node } = window;
  assert.equal(
    document.querySelector('.query code').compareDocumentPosition(document.querySelector('.query .profiler-stack-trace')),
    Node.DOCUMENT_POSITION_FOLLOWING,
  );
  const copied = [];
  navigator.clipboard = { writeText: async text => copied.push(text) };
  const [sql, backtrace] = document.querySelectorAll('.profiler-copy');
  sql.click();
  backtrace.click();
  await tick();
  assert.deepEqual(copied, ["SELECT * FROM users WHERE id < ? AND name = '&lt;'", trace]);
  assert.equal(sql.textContent, 'Copied');

  // Plain HTTP and sandboxed previews may not allow clipboard access.
  delete navigator.clipboard;
  sql.click();
  await tick();
  assert.equal(window.getSelection().toString(), copied[0]);
  assert.equal(sql.textContent, 'Selected');
});

test('shared frames expand independently and copying a folded trace includes every frame', async t => {
  const traces = ['first', 'second', 'third'].map(site => `${site}\r\n${markup}\r\nb\r\nc\r\n`);
  const sql_timings = traces.map((stack_trace_snippet, i) => ({
    start_milliseconds: i, duration_milliseconds: 1, stack_trace_snippet,
  }));
  const page = makePage({ has_sql_timings: true, root: { sql_timings } });
  const window = await loadProfiler(t, { page });
  const { document, navigator } = window;
  const [first, second, third] = document.querySelectorAll('.profiler-stack-trace');
  const [toggle, other] = document.querySelectorAll('.profiler-toggle-frames');
  assert.equal(first.textContent, traces[0]);
  assert.equal(second.textContent, 'second');
  assert.equal(toggle.textContent, 'Show 3 shared frames');
  assert.equal(toggle.getAttribute('aria-expanded'), 'false');
  toggle.click();
  await tick();
  assert.equal(toggle.textContent, 'Hide 3 shared frames');
  assert.equal(toggle.getAttribute('aria-expanded'), 'true');
  assert.equal(second.textContent, traces[1]);
  assert.equal(document.querySelector('img'), null);
  assert.equal(third.textContent, 'third');
  assert.equal(other.getAttribute('aria-expanded'), 'false');
  toggle.click();
  await tick();

  const copy = second.closest('.query').querySelector('.profiler-copy');
  const copied = [];
  navigator.clipboard = { writeText: async text => copied.push(text) };
  copy.click();
  await tick();
  assert.deepEqual(copied, [traces[1]]);
  assert.equal(second.textContent, 'second');
  delete navigator.clipboard;
  copy.click();
  await tick();
  assert.equal(copy.textContent, 'Selected');
  assert.equal(toggle.getAttribute('aria-expanded'), 'true');
  assert.equal(window.getSelection().toString(), traces[1]);
});

test('the snapshots link respects storage support and defaults to visible for older scripts', async t => {
  for (const settings of [{}, { snapshotsSupported: 'true' }, { snapshotsSupported: 'false' }]) {
    const { document } = await loadProfiler(t, { page: makePage(), settings });
    const link = document.querySelector('.profiler-snapshots-page-link');
    assert.equal(!!link, settings.snapshotsSupported !== 'false');
    assert.ok(document.querySelector('.profiler-share-profiler-results'));
  }
});

test('flamegraph history requires explicit storage support, independently of snapshots', async t => {
  for (const supported of [undefined, 'false', 'true']) {
    const settings = { path: '/app/profiles/', snapshotsSupported: 'false', flamegraphsSupported: supported };
    const { document } = await loadProfiler(t, { page: makePage({ has_flamegraph: true }), settings });
    const history = document.querySelector('.profiler-flamegraphs-page-link');
    assert.equal(!!history, supported === 'true');
    if (history) assert.equal(history.getAttribute('href'), 'https://example.test/app/profiles/flamegraphs');
    assert.ok(document.querySelector('.profiler-show-flamegraph'));
  }
});

test('snapshot groups link to their server-provided URLs and display names literally', async t => {
  const url = '/mini-profiler-resources/snapshots?group_name=x';
  const snapshots = { page: 'overview', list: [
    { name: markup, url, worst_score: 125.44, best_score: 12.1, snapshots_count: 3 },
  ] };
  const { document } = await loadProfiler(t, { snapshots });
  assert.equal(document.querySelector('img'), null);
  assert.equal(document.querySelector('.request-group a').getAttribute('href'), `https://example.test${url}`);
  assert.deepEqual(texts(document, '.snapshots-table td'), [markup, '125.4', '12.1', '3']);
});

test('snapshot fields are sorted, filtered case-insensitively, and rendered as text', async t => {
  const snapshots = { group_name: markup, list: [
    { id: 'a', url: '/results?id=a', duration: 15.26, sql_count: 4,
      custom_fields: { [markup]: markup, version: '1.0', team: 'R&amp;D', zero: 0 } },
    { id: 'b', url: '/results?id=b', duration: 20, sql_count: 0,
      custom_fields: { VERSION: '2.0', Secret: 'top', region: 'west' } },
  ] };
  const { document } = await loadProfiler(t, { snapshots, settings: { hiddenCustomFields: 'Version,secret' } });
  assert.equal(document.querySelector('img'), null);
  assert.equal(document.querySelector('h2').textContent, `Snapshots for ${markup}`);
  assert.deepEqual(texts(document, 'th'), ['ID', 'Duration (ms)', 'SQL Count', markup, 'region', 'team', 'zero', 'Age']);
  assert.deepEqual(texts(document, 'tr:first-child td'), ['a', '15.3', '4', markup, '', 'R&amp;D', '0', '']);
  assert.deepEqual(texts(document, 'tr:last-child td'), ['b', '20.0', '0', '', 'west', '', '', '']);
});

test('empty snapshot overviews distinguish disabled, local and transported sampling', async t => {
  for (const [settings, expected] of [
    [{ snapshot_every_n_requests: -1 }, /snapshot_every_n_requests/],
    [{ snapshot_every_n_requests: 1 }, /speed badge.*2xx/],
    [{ snapshot_every_n_requests: 1, transporting: true }, /sent to the configured destination/],
  ]) {
    const { document } = await loadProfiler(t, { snapshots: { page: 'overview', list: [], ...settings } });
    assert.match(document.querySelector('p').textContent, expected);
  }
});

test('empty snapshots render group names, including entity-looking text, literally', async t => {
  for (const [data, expected] of [
    [{ page: 'overview' }, 'No snapshots exist'],
    [{ group_name: markup }, `No snapshots for ${markup}`],
    [{ group_name: 'R&amp;D' }, 'No snapshots for R&amp;D'],
  ]) {
    const { document } = await loadProfiler(t, { snapshots: { ...data, list: [] } });
    assert.equal(document.querySelector('img, table'), null);
    assert.equal(document.querySelector('h2').textContent, expected);
  }
});

test('snapshots reject non-local and javascript URLs in group and row links', async t => {
  const overview = {
    page: 'overview',
    list: [
      { name: 'bad-js', url: 'javascript:alert(1)', worst_score: 10, best_score: 5, snapshots_count: 1 },
      { name: 'bad-origin', url: 'https://evil.test/snapshots', worst_score: 10, best_score: 5, snapshots_count: 1 },
      { name: 'good', url: '/mini-profiler-resources/snapshots?group_name=ok', worst_score: 10, best_score: 5, snapshots_count: 1 },
    ],
  };
  const { document: overviewDoc } = await loadProfiler(t, { snapshots: overview });
  const groupCells = [...overviewDoc.querySelectorAll('.request-group')];
  assert.equal(groupCells[0].querySelector('a'), null);
  assert.equal(groupCells[0].textContent, 'bad-js');
  assert.equal(groupCells[1].querySelector('a'), null);
  assert.equal(groupCells[1].textContent, 'bad-origin');
  assert.equal(groupCells[2].querySelector('a').getAttribute('href'), 'https://example.test/mini-profiler-resources/snapshots?group_name=ok');

  const group = {
    group_name: 'ok',
    list: [
      { id: 'bad', url: 'javascript:alert(1)', duration: 5, sql_count: 1 },
      { id: 'encoded-traversal', url: '/a/%2e%2e//evil.test/x', duration: 5, sql_count: 1 },
      { id: 'good', url: '/mini-profiler-resources/results?id=good', duration: 5, sql_count: 1 },
    ],
  };
  const { document: groupDoc } = await loadProfiler(t, { snapshots: group });
  const rows = [...groupDoc.querySelectorAll('tbody tr')];
  assert.equal(rows[0].cells[0].querySelector('a'), null);
  assert.equal(rows[0].cells[0].textContent, 'bad');
  assert.equal(rows[1].cells[0].querySelector('a'), null);
  assert.equal(rows[1].cells[0].textContent, 'encoded-traversal');
  assert.equal(rows[2].cells[0].querySelector('a').getAttribute('href'), 'https://example.test/mini-profiler-resources/results?id=good');
});

function makeLargeSqlPage(count) {
  const sql_timings = Array.from({ length: count }, (_, i) => ({
    execute_type: 3,
    start_milliseconds: i * 2 + 1,
    duration_milliseconds: 0.5,
    is_duplicate: i % 10 === 0,
    formatted_command_string: `SELECT &quot;id&quot; FROM &quot;books&quot; WHERE id = ${i}`,
    parameters: [['id', i]],
  }));
  return makePage({
    has_sql_timings: true,
    has_duplicate_sql_timings: true,
    sql_count: count,
    duration_milliseconds: count * 2 + 10,
    root: {
      id: 'root',
      name: 'GET /books',
      duration_milliseconds: count * 2 + 10,
      has_sql_timings: true,
      sql_timings,
    },
    n_plus_one: [{ queries: [120, 125, 195].map(index => ['root', index]) }],
  });
}

function mockAnimationFrames(w) {
  let nextId = 1;
  const frames = new Map();
  w.requestAnimationFrame = cb => {
    const id = nextId++;
    frames.set(id, cb);
    return id;
  };
  w.cancelAnimationFrame = id => { frames.delete(id); };
  return {
    pending: () => frames.size,
    async step() {
      const current = [...frames.values()];
      frames.clear();
      for (const cb of current) cb(0);
      await tick();
    },
  };
}

test('large SQL lists render progressively, keep order/gaps/copy, and highlight on intersection or flush on print', async t => {
  let raf;
  let observerCallback;
  const observed = new Set();
  const window = await loadProfiler(t, {
    page: makeLargeSqlPage(200),
    setup(w) {
      raf = mockAnimationFrames(w);
      w.IntersectionObserver = class {
        constructor(cb) { observerCallback = cb; }
        observe(el) { observed.add(el); }
        unobserve(el) { observed.delete(el); }
        disconnect() { observed.clear(); }
      };
    },
  });
  const { document } = window;
  // First paint renders only the initial chunk and defers syntax-highlight spans.
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-query-key]').length, 60);
  assert.equal(document.querySelectorAll('.profiler-queries .kwd').length, 0);
  assert.equal(
    document.querySelector('tr[data-query-key="root:0"] code').textContent,
    'SELECT "id" FROM "books" WHERE id = 0; [id, 0]',
  );
  assert.ok(document.querySelector('tr[data-query-key="root:0"] .profiler-warning'));

  // Post-paint effects attach IntersectionObserver and schedule the next chunk.
  await raf.step();
  const firstPre = document.querySelector('tr[data-query-key="root:0"] pre');
  assert.ok(observed.has(firstPre));
  observerCallback([{ target: firstPre, isIntersecting: true }]);
  await tick();
  assert.ok(document.querySelectorAll('tr[data-query-key="root:0"] .kwd').length > 0);
  assert.equal(document.querySelectorAll('tr[data-query-key="root:1"] .kwd').length, 0);

  // Next frame mounts the second chunk in order.
  await raf.step();
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-query-key]').length, 160);

  // beforeprint is installed in a layout effect and synchronously commits all remaining rows.
  window.dispatchEvent(new window.Event('beforeprint'));
  const allRows = [...document.querySelectorAll('.profiler-queries tr[data-query-key]')];
  assert.equal(allRows.length, 200);
  assert.equal(allRows[0].dataset.queryKey, 'root:0');
  assert.equal(allRows[199].dataset.queryKey, 'root:199');
  assert.equal(document.querySelectorAll('.profiler-gap-info').length, 201);
});

test('beforeprint synchronously flushes all SQL rows immediately after initial mount without awaiting effects', async t => {
  const window = await loadProfiler(t, {
    page: makeLargeSqlPage(200),
    setup(w) { mockAnimationFrames(w); },
  });
  const { document } = window;
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-query-key]').length, 60);
  window.dispatchEvent(new window.Event('beforeprint'));
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-query-key]').length, 200);
});

test('N+1 selection on a large SQL list jumps to the first matching chunk and highlights subsequent chunks without unmounting', async t => {
  let raf;
  const scrolls = [];
  const window = await loadProfiler(t, {
    page: makeLargeSqlPage(200),
    setup(w) {
      raf = mockAnimationFrames(w);
      w.scrollBy = (x, y) => scrolls.push([x, y]);
    },
  });
  const { document } = window;
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-query-key]').length, 60);

  // Clicking the N+1 warning targeting indices 120, 125, 195 renders through chunk 2 (160 rows) immediately.
  document.querySelector('.profiler-n-plus-one').click();
  await tick();
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-query-key]').length, 160);
  assert.equal(scrolls.length, 1);
  assert.deepEqual(
    [...document.querySelectorAll('.profiler-query-highlight')].map(r => r.dataset.queryKey),
    ['root:120', 'root:125'],
  );

  // Progressive chunk appends highlight only newly mounted rows without rescanning or re-highlighting earlier rows.
  const panel = document.querySelector('.profiler-queries');
  const origQuerySelectorAll = panel.querySelectorAll.bind(panel);
  let panelQueryCalls = 0;
  panel.querySelectorAll = (...args) => {
    panelQueryCalls++;
    return origQuerySelectorAll(...args);
  };
  const row120 = document.querySelector('tr[data-query-key="root:120"]');
  const origAdd = row120.classList.add.bind(row120.classList);
  let row120AddCalls = 0;
  row120.classList.add = (...args) => {
    row120AddCalls++;
    return origAdd(...args);
  };

  while (raf.pending() > 0) await raf.step();
  assert.equal(panelQueryCalls, 0);
  assert.equal(row120AddCalls, 0);
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-query-key]').length, 200);
  assert.equal(scrolls.length, 1);
  assert.deepEqual(
    [...document.querySelectorAll('.profiler-query-highlight')].map(r => r.dataset.queryKey),
    ['root:120', 'root:125', 'root:195'],
  );

  // Re-selecting rescans all mounted rows, scrolls again, and reapplies highlights to all matches.
  document.querySelector('.profiler-n-plus-one').click();
  await tick();
  assert.equal(scrolls.length, 2);
  assert.equal(row120AddCalls, 1);
  assert.deepEqual(
    [...document.querySelectorAll('.profiler-query-highlight')].map(r => r.dataset.queryKey),
    ['root:120', 'root:125', 'root:195'],
  );

  // Clicking All SQL clears every highlight across all chunks and keeps all 200 rows mounted.
  document.querySelector('.profiler-all-sql').click();
  await tick();
  assert.equal(document.querySelector('.profiler-query-highlight'), null);
  assert.equal(document.querySelectorAll('.profiler-queries tr[data-query-key]').length, 200);
});

