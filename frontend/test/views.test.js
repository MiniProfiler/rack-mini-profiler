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

test('snapshot groups link to their server-provided URLs and display names literally', async t => {
  const url = '/mini-profiler-resources/snapshots?group_name=x';
  const snapshots = { page: 'overview', list: [
    { name: markup, url, worst_score: 125.44, best_score: 12.1, snapshots_count: 3 },
  ] };
  const { document } = await loadProfiler(t, { snapshots });
  assert.equal(document.querySelector('img'), null);
  assert.equal(document.querySelector('.request-group a').getAttribute('href'), url);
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
